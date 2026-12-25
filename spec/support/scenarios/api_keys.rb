# frozen_string_literal: true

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
