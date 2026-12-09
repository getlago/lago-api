# frozen_string_literal: true

module Organizations
  # Creates a self-serve production organization and its sandbox, each with its own API key and billing entity, all
  # or nothing. Callers gate on self-serve; this service does not.
  class CreateSelfServeService < BaseService
    Result = BaseResult[:organization, :sandbox_organization]

    SANDBOX_NAME_SUFFIX = " Sandbox"
    SANDBOX_SLUG_SUFFIX = "-sandbox"
    # 32 characters of the production slug plus the suffix fill the 40-character slug cap.
    SANDBOX_SLUG_BASE_LENGTH = 32
    # Every pair starts on billing v2 with its contract wallets, the ClickHouse event store with its usage
    # optimisations and the premium integrations of the self-serve plan, on top of what an admin passes. A
    # development or test install without ClickHouse keeps the PostgreSQL store, which is the only one it can write
    # events to.
    FEATURE_FLAGS = %w[
      product_catalog catalog_wallets charge_filters_single_scan incremental_charge_cache persisted_recurring_values
      recurring_aggregation_snapshots usage_prefilter_incremental
    ].freeze
    PREMIUM_INTEGRATIONS = %w[analytics_dashboards api_permissions issue_receipts multi_entities_pro revenue_analytics].freeze

    def initialize(name:, document_numbering: "per_organization", timezone: nil, premium_integrations: [], feature_flags: [],
      allow_links_in_name: false, activation_status: Organization::ACTIVATION_STATUSES[:active])
      @name = name
      @activation_status = activation_status
      @allow_links_in_name = allow_links_in_name
      @document_numbering = document_numbering
      @timezone = timezone
      @premium_integrations = premium_integrations
      @feature_flags = feature_flags
      super
    end

    def call
      name_result = ValidateNameService.call(name:, allow_links: allow_links_in_name)
      return result.fail_with_error!(name_result.error) unless name_result.success?

      unless Array(feature_flags).all? { FeatureFlag.valid?(it) }
        return result.validation_failure!(errors: {feature_flags: ["value_is_invalid"]})
      end

      # A savepoint inside a caller's transaction, so a failed sandbox leaves no production behind.
      ActiveRecord::Base.transaction(requires_new: true) do
        # Only the production can wait for a payment method: the sandbox is open from the start.
        production = CreateService.call!(
          **shared_attributes, name: name_result.name, environment: "production", activation_status:
        ).organization
        sandbox = CreateService.call!(
          **shared_attributes.except(:premium_integrations, :feature_flags),
          name: "#{name_result.name}#{SANDBOX_NAME_SUFFIX}",
          slug: sandbox_slug(production),
          environment: "sandbox",
          production_organization_id: production.id
        ).organization

        # One service owns the copied settings, at creation as on every later production change.
        SyncSandboxSettingsService.call!(organization: production)

        result.organization = production
        result.sandbox_organization = sandbox.reload
      end

      result
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    end

    private

    attr_reader :name, :document_numbering, :timezone, :premium_integrations, :feature_flags, :allow_links_in_name,
      :activation_status

    def shared_attributes
      {document_numbering:, timezone:, premium_integrations: (PREMIUM_INTEGRATIONS + Array(premium_integrations)).uniq,
       feature_flags: (FEATURE_FLAGS + Array(feature_flags)).uniq, clickhouse_events_store: Events::Stores::StoreFactory.supports_clickhouse?, self_serve: true}
    end

    # A taken slug gets a short random suffix. A concurrent writer of the same slug hits the unique index, which
    # CreateService answers as value_already_exist on slug.
    def sandbox_slug(production)
      base = production.slug.first(SANDBOX_SLUG_BASE_LENGTH).sub(/-+\z/, "")
      candidate = "#{base}#{SANDBOX_SLUG_SUFFIX}"
      while Organization.exists?(slug: candidate)
        candidate = "#{base.first(28).sub(/-+\z/, "")}#{SANDBOX_SLUG_SUFFIX}-#{SecureRandom.alphanumeric(3).downcase}"
      end
      candidate
    end
  end
end
