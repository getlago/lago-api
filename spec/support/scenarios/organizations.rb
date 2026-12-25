# frozen_string_literal: true

module Scenarios
  # The organization a scenario runs in, bound as `$organization`, and its sandbox as `$sandbox`:
  # - the `organization` key of the file or of a test (feature flags, premium, integrations, self-serve);
  # - the `organization` step, which changes it in the middle of a scenario;
  # - the `organization` option, which runs a request in `$organization` or `$sandbox`.
  class Organizations
    KEYS = %w[feature_flags premium premium_integrations webhook_endpoint self_serve sandbox].freeze
    SANDBOX_KEYS = %w[feature_flags premium_integrations].freeze
    # The organization keys an `organization` step can change.
    STEP_KEYS = %w[feature_flags premium_integrations self_serve].freeze
    # The organizations a request can run in.
    REFERENCES = %w[$organization $sandbox].freeze
    # ENV of the shared context "with self-serve enabled".
    SELF_SERVE_ENV = {"LAGO_SELF_SERVE_ENABLED" => "true", "LAGO_SELF_SERVE_REQUIRE_PAYMENT_METHOD" => "false"}.freeze

    def install(config)
      config.key "organization",
        merge: :merge,
        default: {},
        validate: ->(organization, at) { validate(organization || {}, at) },
        binds: ->(organization) { organization.key?("sandbox") ? %w[organization sandbox] : %w[organization] },
        metadata: ->(organization) { organization["premium"] ? {premium: true} : {} }
      config.action "organization",
        binds: false,
        validate: lambda { |step, at, _load|
          args = step.args
          at.call("`organization` takes #{STEP_KEYS.join(", ")}") unless args.is_a?(Hash) && args.any? && (args.keys - STEP_KEYS).empty?
          validate(args, at) if args.is_a?(Hash)
        },
        call: ->(context, step) { change(context, step.args) }
      config.option "organization",
        on: %i[http graphql catalog builder],
        in_setup: true,
        validate: lambda { |_step, organization, at, _load|
          at.call("`organization` takes #{REFERENCES.join(" or ")}") unless REFERENCES.include?(organization)
        }
      config.before_scenario { |context| create(context) }
    end

    private

    def validate(organization, at)
      at.call("`organization` takes a hash") unless organization.is_a?(Hash)
      unknown = organization.keys - KEYS
      at.call("unknown `organization` keys #{unknown}") if unknown.any?
      flags = organization.fetch("feature_flags", [])
      unless flags.is_a?(Array) && (flags - FeatureFlag::DEFINITION.keys).empty?
        at.call("`feature_flags` takes a list of #{FeatureFlag::DEFINITION.keys.join(", ")}")
      end
      integrations = organization.fetch("premium_integrations", [])
      unless integrations.is_a?(Array) && (integrations - Organization::PREMIUM_INTEGRATIONS).empty?
        at.call("`premium_integrations` takes a list of Organization::PREMIUM_INTEGRATIONS")
      end
      sandbox = organization.fetch("sandbox", {})
      unless sandbox.is_a?(Hash) && (sandbox.keys - SANDBOX_KEYS).empty?
        at.call("`sandbox` takes #{SANDBOX_KEYS.join(", ")}")
      end
      sandbox_flags = sandbox.fetch("feature_flags", [])
      unless sandbox_flags.is_a?(Array) && (sandbox_flags - FeatureFlag::DEFINITION.keys).empty?
        at.call("the `feature_flags` of `sandbox` take a list of #{FeatureFlag::DEFINITION.keys.join(", ")}")
      end
      sandbox_integrations = sandbox.fetch("premium_integrations", [])
      unless sandbox_integrations.is_a?(Array) && (sandbox_integrations - Organization::PREMIUM_INTEGRATIONS).empty?
        at.call("the `premium_integrations` of `sandbox` take a list of Organization::PREMIUM_INTEGRATIONS")
      end
      %w[premium webhook_endpoint self_serve].each do |key|
        at.call("`#{key}` takes true or false") if organization.key?(key) && ![true, false].include?(organization[key])
      end
    end

    def create(context)
      settings = context.scenario.key("organization")
      Env.merge(context, SELF_SERVE_ENV) if settings["self_serve"]
      organization = context.host.create(
        :organization,
        webhook_url: nil,
        feature_flags: settings.fetch("feature_flags", []),
        premium_integrations: settings.fetch("premium_integrations", [])
      )
      context.bind("organization", organization)
      create_sandbox(context, organization, settings["sandbox"]) if settings.key?("sandbox")
    end

    # The sandbox of the organization, bound as `$sandbox`. Its webhooks and
    # activity logs are not read.
    def create_sandbox(context, organization, settings)
      context.bind("sandbox", context.host.create(
        :organization, :sandbox,
        production_organization: organization,
        self_serve: organization.self_serve,
        webhook_url: nil,
        feature_flags: settings.fetch("feature_flags", []),
        premium_integrations: settings.fetch("premium_integrations", [])
      ))
    end

    # Changes the organization in the middle of a scenario: each key given
    # replaces the value of the `organization` of the file. Binds nothing.
    def change(context, settings)
      attributes = settings.slice("feature_flags", "premium_integrations")
      context.bindings["organization"].update!(attributes) if attributes.any?
      if settings.key?("self_serve")
        Env.remove(context, SELF_SERVE_ENV.keys)
        Env.merge(context, SELF_SERVE_ENV) if settings["self_serve"]
      end
      nil
    end
  end
end
