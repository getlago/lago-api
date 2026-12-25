# frozen_string_literal: true

# Temporary: the extensions of the scenario runner that do not have their own file yet.
# The library code among them is plain Ruby, and several files are joined here.
# rubocop:disable Rails, Lint/DuplicateRequire

module Scenarios
  # API keys: a REST request carries the key created with its organization, or the one its `api_key`
  # option names. The `api_key` builder creates one more key, with its own permissions.
  class ApiKeys
    # The `status`, `code` and `details` of a REST error.
    ERROR = lambda { |response, body|
      body = {} unless body.is_a?(Hash)
      {"status" => response.status, "code" => body["code"], "details" => body["error_details"] || body["details"]}
    }

    def install(config)
      config.builder "api_key",
        validate: lambda { |step, at, _load|
          args = step.args
          at.call("`api_key` takes `permissions`") if (args.keys - %w[permissions]).any?
          permissions = args.fetch("permissions", {})
          valid = permissions.is_a?(Hash) && (permissions.keys - ApiKey::RESOURCES).empty? &&
            permissions.values.all? { |modes| modes.is_a?(Array) && (modes - ApiKey::MODES).empty? }
          at.call("`permissions` takes `{ resource: [read, write] }` with ApiKey::RESOURCES") unless valid
        },
        call: ->(context, step) { create(context, step) }
      config.option "api_key", on: %i[http catalog_http]
    end

    # The authentication of the HTTP steps.
    def authenticate(request, context, step)
      key = step.options["api_key"] || default_key(context, step.options.fetch("organization") { context.bindings["organization"] })
      request.headers["Authorization"] = "Bearer #{key.value}"
    end

    private

    def create(context, step)
      organization = step.options.fetch("organization") { context.bindings["organization"] }
      api_key = context.host.create(:api_key, organization:, name: step.name,
        permissions: step.args.fetch("permissions", ApiKey.default_permissions))
      (context.state(self)[:ids] ||= []) << api_key.id
      api_key
    end

    # The key created with the organization: the keys a scenario adds in `setup` are used only when a step names them.
    def default_key(context, organization)
      organization.api_keys.where.not(id: context.state(self)[:ids] || []).order(:created_at, :id).first
    end
  end
end

module Scenarios
  # The interface a step runs through: `api_version` (REST v1 or v2) and `via` (REST or GraphQL), on the
  # file, on a test or on a step that uses an action of actions.yml.
  class Interfaces
    API_VERSIONS = [1, 2].freeze
    # The `via` option of a step: which action of the name it runs.
    VIAS = %w[rest graphql].freeze

    def install(config)
      config.key "api_version",
        default: 1,
        validate: ->(version, at) { at.call("`api_version` must be one of #{API_VERSIONS.join(", ")}") unless API_VERSIONS.include?(version) }
      config.key "via", validate: ->(via, at) { validate_via(via, at) }
      config.option "api_version", on: [:catalog_http]
      config.option "via", on: [:catalog], validate: ->(_step, via, at, _load) { validate_via(via, at) }
    end

    # A path that does not start with `/` is relative to the api_version of the scenario.
    def base_path(context, _step)
      "/api/v#{context.scenario.key("api_version")}/"
    end

    # How actions.yml picks the action of a name: a step runs the REST action of its `api_version`, else
    # of the scenario, and the GraphQL one with `via: graphql`. With `via: graphql` on the file or the
    # test, an action with a GraphQL action runs it, unless the step says `via: rest`.
    def catalog_settings
      {
        variant: {
          key: "api_version",
          values: API_VERSIONS,
          requested: ->(step, _load) { step.options["api_version"] },
          default: ->(_step, load) { load.key("api_version") }
        },
        interface: ->(step, load, has_graphql) { step.options.fetch("via") { load.key("via") if has_graphql } },
        path: method(:versioned),
        strip: %w[api_version via]
      }
    end

    private

    def validate_via(via, at)
      at.call("`via` must be one of #{VIAS.join(", ")}") unless VIAS.include?(via)
    end

    # A path under /api/ is kept; any other is relative to `api_version`, or
    # to the api_version of the scenario when the action gives none.
    def versioned(path, entry)
      return path if path.start_with?("/api/")

      path = path.delete_prefix("/")
      entry["api_version"] ? "/api/v#{entry["api_version"]}/#{path}" : path
    end
  end
end

module Scenarios
  # Runs GraphQL queries for a scenario: GraphQLHelper defines `controller`,
  # which a request spec already has.
  class GraphQLClient
    include GraphQLHelper
  end

  # Members: the `membership` builder creates a member with a role, and a GraphQL step runs in the
  # process as its `user` (an admin by default), with the permissions of the role or its `permissions`.
  # It is also the executor of the GraphQL steps.
  class Members
    ROLES = %w[admin manager finance].freeze

    def install(config)
      config.builder "membership",
        validate: lambda { |step, at, _load|
          at.call("`membership` takes `role`") if (step.args.keys - %w[role]).any?
          at.call("a `membership` is also a member of the sandbox: it takes no `organization`") if step.options.key?("organization")
          at.call("`role` must be one of #{ROLES.join(", ")}") if step.args.key?("role") && !ROLES.include?(step.args["role"])
        },
        call: ->(context, step) { create(context, step.args) }
      config.option "user", on: %i[graphql catalog_graphql]
      config.option "permissions",
        on: %i[graphql catalog_graphql],
        validate: lambda { |_step, permissions, at, _load|
          unknown = permissions.is_a?(Array) ? permissions - Permission::DATA.keys : nil
          at.call("`permissions` takes a list of config/permissions.yml permissions: #{unknown}") unless unknown&.empty?
        }
    end

    # The executor of the GraphQL steps: the query runs in the process, as a member of the organization.
    def call(context, step, query:, variables:)
      options = step.options
      membership = options["user"] || default_admin(context)
      organization = options.fetch("organization") { context.bindings["organization"] }
      role = roles(context).fetch(membership.id)
      membership = membership.user.memberships.find_by!(organization:) unless membership.organization == organization
      GraphQLClient.new.execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        current_membership: membership,
        permissions: options.fetch("permissions") { Permission.permissions_hash(role) },
        query:,
        variables:
      ).to_h
    end

    private

    # A member of the organization, and of its sandbox when it has one, with the same role.
    def create(context, args)
      role = args.fetch("role", "admin")
      membership = context.host.create(:membership, organization: context.bindings["organization"], role: predefined_role(context, role))
      if (sandbox = context.bindings["sandbox"])
        context.host.create(:membership, organization: sandbox, user: membership.user, role: predefined_role(context, role))
      end
      roles(context)[membership.id] = role
      membership
    end

    # The admin member that runs the GraphQL steps without `user`.
    def default_admin(context)
      context.state(self)[:admin] ||= create(context, {})
    end

    def roles(context)
      context.state(self)[:roles] ||= {}
    end

    def predefined_role(context, code)
      Role.find_by(code:, organization_id: nil) || context.host.create(:role, code.to_sym)
    end
  end
end

module Scenarios
  # `perform_billing` runs the billing clocks at the current time of the example (ScenariosHelper#perform_billing).
  class Billing
    def install(config)
      config.action "perform_billing",
        binds: false,
        validate: ->(step, at, _load) { at.call("`perform_billing` takes no argument") unless step.args.nil? },
        call: lambda { |context, _step|
          context.host.perform_billing
          nil
        }
    end
  end
end

module Scenarios
  # The `webhooks` step: the bodies the app posts to the endpoint of the organization, in order. The
  # endpoint is created with the organization, unless its `webhook_endpoint` is false.
  class Webhooks
    # The endpoint of the organization: the runner records what the app posts to it.
    URL = "https://webhooks.scenarios.test/lago"

    def install(config)
      config.use Scenarist::RecordedCalls.new(
        name: "webhooks",
        type_key: "webhook_type",
        types: -> { SendWebhookJob::WEBHOOK_SERVICES.keys },
        validate: lambda { |_step, at, load|
          at.call("`webhooks` needs the webhook endpoint of the organization") if load.key("organization")["webhook_endpoint"] == false
        },
        start: lambda { |context, recorder|
          next if context.scenario.key("organization")["webhook_endpoint"] == false

          context.bindings["organization"].webhook_endpoints.create!(webhook_url: URL)
          Scenarist::RecordedCalls::WebMock.capture(context, recorder, URL)
        }
      )
    end
  end
end

module Scenarios
  # The `activity_logs` step: the activity logs the app produced. In a scenario that reads them, they
  # are on, as with Kafka and ClickHouse, and their messages are kept instead of being sent.
  class ActivityLogs
    TOPIC = "scenarios_activity_logs"

    def install(config)
      config.use Scenarist::RecordedCalls.new(
        name: "activity_logs",
        type_key: "activity_type",
        types: -> { Clickhouse::ActivityLog::ACTIVITY_TYPES.values },
        start: ->(context, recorder) { record(context, recorder) if recorder.used?(context) }
      )
    end

    private

    def record(context, recorder)
      Env.merge(context, "LAGO_KAFKA_ACTIVITY_LOGS_TOPIC" => TOPIC)
      keep = ->(message) { recorder.record(context, JSON.parse(message[:payload])) if message[:topic] == TOPIC }
      context.host.instance_exec do
        allow(Utils::ActivityLog).to receive(:available?).and_return(true)
        producer = instance_double(WaterDrop::Producer)
        allow(Karafka).to receive(:producer).and_return(producer)
        allow(producer).to receive(:produce_async) { |message| keep.call(message) }
        allow(producer).to receive(:produce_many_async) { |messages| messages.each { |message| keep.call(message) } }
      end
    end
  end
end

module Scenarios
  # The rules of the Lago scenario files:
  # - a file says `kind: flow`, and starts with a comment: what it checks and the code that decides it;
  # - `pins: [BUG-PLANS-1]` marks a scenario that reproduces a known bug: it expects the correct values
  #   and runs as pending until the bug is fixed. A canary cannot pin a bug.
  class Policies
    PIN = /\A[A-Z]+(-[A-Z]+)*-\d+\z/

    def install(config)
      config.kind "flow"
      config.kind_required = true
      config.policy(stage: :source) do |file, invalid|
        unless File.foreach(file).first.to_s.start_with?("#")
          invalid.call("the file must start with a comment: what it checks and the code that decides it")
        end
      end
      config.key "pins",
        validate: lambda { |pins, at|
          valid = pins.is_a?(Array) && pins.any? && pins.all? { |pin| pin.is_a?(String) && PIN.match?(pin) }
          at.call("`pins` must be a list of bug ids, such as BUG-PLANS-1") unless valid
        },
        metadata: ->(pins) { pins ? {pending: "Known failure: #{pins.join(", ")}"} : {} }
      config.policy { |data, invalid| invalid.call("a canary cannot pin a bug") if data["canary"] && data.key?("pins") }
    end
  end
end
# rubocop:enable Rails, Lint/DuplicateRequire
