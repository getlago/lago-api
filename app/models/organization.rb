# frozen_string_literal: true

class Organization < ApplicationRecord
  include PaperTrailTraceable
  include OrganizationTimezone
  include Currencies
  include Organizations::AuthenticationMethods
  include HasFeatureFlags
  include Organizations::Sluggable

  EMAIL_SETTINGS = [
    "invoice.finalized",
    "credit_note.created",
    "payment_receipt.created"
  ].freeze

  # NOTE: Every field a customer can send from the customer portal. A spec checks it matches the portal update
  #       input, so a new portal field has to be added here, and its default lock decided, before it ships.
  CUSTOMER_PORTAL_FIELDS = %w[
    customer_type
    document_locale
    email
    firstname
    lastname
    legal_name
    name
    tax_identification_number
    address_line1
    address_line2
    city
    country
    state
    zipcode
    shipping_address
  ].freeze

  # NOTE: Country, zipcode and tax identification number drive the EU tax rate applied to the customer,
  #       so they stay merchant owned unless the organization explicitly unlocks them in the customer portal.
  DEFAULT_CUSTOMER_PORTAL_LOCKED_FIELDS = %w[country tax_identification_number zipcode].freeze

  MULTI_ENTITIES_MAX = {
    default: 1,
    pro: 2,
    enterprise: Float::INFINITY
  }.freeze

  ENVIRONMENTS = {
    production: "production",
    sandbox: "sandbox"
  }.freeze

  # The API key cache keeps the organization's attributes, so a change of status expires it in an `after_commit` block,
  # or REST reads the old one.
  ACTIVATION_STATUSES = {
    pending_payment_method: "pending_payment_method",
    active: "active",
    deactivated: "deactivated"
  }.freeze

  # Why CS deactivated a production organization. Never shown to the organization's members or in an API error.
  DEACTIVATION_REASONS = {
    payment_overdue: "payment_overdue",
    fraud: "fraud",
    terms_violation: "terms_violation",
    compliance: "compliance",
    customer_request: "customer_request",
    other: "other"
  }.freeze

  # The reasons that lock the production organization's sandbox too.
  SANDBOX_LOCKING_DEACTIVATION_REASONS = %w[fraud terms_violation compliance].freeze

  DEACTIVATION_NOTE_MAX_LENGTH = 400

  EVENTS_STORES = {
    clickhouse: "clickhouse",
    postgres: "postgres"
  }.freeze

  DOCUMENT_NUMBERINGS = [
    :per_customer,
    :per_organization
  ].freeze

  NON_PREMIUM_INTEGRATIONS = %w[
    anrok
  ].freeze

  PREMIUM_INTEGRATIONS = %w[
    beta_payment_authorization
    netsuite
    okta
    entra_id
    avalara
    xero
    quickbooks
    progressive_billing
    lifetime_usage
    hubspot
    auto_dunning
    revenue_analytics
    salesforce
    api_permissions
    revenue_share
    remove_branding_watermark
    manual_payments
    from_email
    issue_receipts
    preview
    multi_entities_pro
    multi_entities_enterprise
    analytics_dashboards
    forecasted_usage
    projected_usage
    custom_roles
    events_targeting_wallets
    security_logs
    granular_lifetime_usage
    order_forms
    revenue_recognition
    agent_storefront
    scim
    fonoa
  ].freeze

  SECURITY_LOGS_RETENTION_DAYS = 90

  INTEGRATIONS = (NON_PREMIUM_INTEGRATIONS + PREMIUM_INTEGRATIONS).freeze

  self.ignored_columns += [:clickhouse_aggregation, :pre_filter_events, :clickhouse_deduplication_enabled]

  # Declared, so the model loads in older migrations that run before the columns exist. Saving still fails there:
  # the validations read `self_serve` and `production_organization_id`, which do not exist yet either.
  attribute :environment, :string
  attribute :activation_status, :string
  attribute :deactivation_reason, :string

  enum :document_numbering, DOCUMENT_NUMBERINGS, validate: true
  enum :environment, ENVIRONMENTS, validate: true
  enum :activation_status, ACTIVATION_STATUSES, prefix: true, validate: true
  enum :deactivation_reason, DEACTIVATION_REASONS, prefix: :deactivated_for, validate: {allow_nil: true}

  normalizes :email, with: ->(email) { EmailSanitizer.call(email) }

  has_many :activity_logs, class_name: "Clickhouse::ActivityLog"
  has_many :ai_conversations
  has_many :api_logs, class_name: "Clickhouse::ApiLog"
  # The keys of the organization. The short-lived keys minted for the AI agent are kept apart,
  # so they never show in the dashboard or replace the organization's own keys.
  has_many :api_keys, -> { where(membership_id: nil) }
  has_many :member_api_keys, -> { where.not(membership_id: nil) }, class_name: "ApiKey"
  has_many :security_logs, class_name: "Clickhouse::SecurityLog"
  has_many :billing_entities, -> { active }
  has_many :all_billing_entities, class_name: "BillingEntity"
  has_many :memberships
  has_many :active_memberships, -> { active }, class_name: "Membership"
  has_many :users, through: :memberships

  # TODO: Remove in favor of admins through admin_membership_roles
  has_many :admins_memberships, -> { active.admins }, class_name: "Membership"
  has_many :admins, through: :admins_memberships, source: :user
  # New way to access admin users
  has_many :membership_roles, through: :active_memberships
  has_many :admin_membership_roles, -> { admins }, through: :active_memberships, source: :membership_roles
  has_many :admin_memberships, through: :admin_membership_roles, source: :membership
  has_many :admin_users, through: :admin_memberships, source: :user

  has_many :billable_metrics
  has_many :plans
  has_many :charges
  has_many :fixed_charges
  has_many :charge_filters
  has_many :product_categories
  has_many :products
  has_many :product_filters
  has_many :rate_cards
  has_many :rate_card_rates
  has_many :catalog_plans
  has_many :pricing_units
  has_many :customers
  has_many :subscriptions
  has_many :contracts
  has_many :activation_rules, class_name: "Subscription::ActivationRule"
  has_many :invoices
  has_many :billing_operations
  has_many :credit_notes
  has_many :fees
  has_many :events
  has_many :coupons
  has_many :applied_coupons
  has_many :add_ons
  has_many :daily_usages
  has_many :invites
  has_many :integrations, class_name: "Integrations::BaseIntegration"
  has_many :payment_methods
  has_many :payment_providers, class_name: "PaymentProviders::BaseProvider"
  has_many :payment_receipts
  has_many :payment_requests
  has_many :streaming_destinations, class_name: "StreamingDestinations::BaseDestination"
  has_many :taxes
  has_many :wallets
  has_many :wallet_transactions
  has_many :webhook_endpoints
  has_many :webhooks
  has_many :cached_aggregations
  has_many :recurring_aggregation_snapshots
  has_many :contract_recurring_aggregation_snapshots
  has_many :data_exports
  has_many :error_details
  has_many :dunning_campaigns
  has_many :roles
  has_many :quotes
  has_many :quote_versions
  has_many :order_forms
  has_many :orders
  has_many :activity_logs, class_name: "Clickhouse::ActivityLog"
  has_many :features, class_name: "Entitlement::Feature"
  has_many :privileges, class_name: "Entitlement::Privilege"
  has_many :entitlements, class_name: "Entitlement::Entitlement"
  has_many :entitlement_values, class_name: "Entitlement::EntitlementValue"
  has_many :subscription_feature_removals, class_name: "Entitlement::SubscriptionFeatureRemoval"

  has_many :usage_attribution_types
  has_many :usage_attribution_values

  has_many :x402_connections, class_name: "X402::Connection"
  has_many :x402_settlements, class_name: "X402::Settlement"
  has_many :x402_sign_in_nonces, class_name: "X402::SignInNonce"

  has_many :scim_tokens
  has_many :scim_identities
  has_many :scim_groups
  has_many :scim_group_members
  has_many :scim_group_roles

  has_many :subscription_activities, class_name: "UsageMonitoring::SubscriptionActivity"
  has_many :alerts, class_name: "UsageMonitoring::Alert"
  has_many :triggered_alerts, -> { triggered }, class_name: "UsageMonitoring::TriggeredAlert"
  has_many :contract_alerts, class_name: "UsageMonitoring::ContractAlert"
  has_many :contract_activities, class_name: "UsageMonitoring::ContractActivity"
  has_many :pending_vies_checks

  has_many :stripe_payment_providers, class_name: "PaymentProviders::StripeProvider"
  has_many :gocardless_payment_providers, class_name: "PaymentProviders::GocardlessProvider"
  has_many :cashfree_payment_providers, class_name: "PaymentProviders::CashfreeProvider"
  has_many :adyen_payment_providers, class_name: "PaymentProviders::AdyenProvider"

  has_many :hubspot_integrations, class_name: "Integrations::HubspotIntegration"
  has_many :netsuite_integrations, class_name: "Integrations::NetsuiteIntegration"
  has_many :xero_integrations, class_name: "Integrations::XeroIntegration"
  has_many :quickbooks_integrations, class_name: "Integrations::QuickbooksIntegration"
  has_one :salesforce_integration, class_name: "Integrations::SalesforceIntegration"
  has_many :agent_storefront_integrations, class_name: "Integrations::AgentStorefrontIntegration"

  has_one :applied_dunning_campaign, -> { where(applied_to_organization: true) }, class_name: "DunningCampaign"
  has_one :default_billing_entity, -> { active.order(created_at: :asc) }, class_name: "BillingEntity"

  belongs_to :production_organization, class_name: "Organization", optional: true, inverse_of: :sandbox_organization
  belongs_to :deactivated_by_user, class_name: "User", optional: true
  # No path deletes an organization today; a future one gets an error instead of the foreign key's exception.
  has_one :sandbox_organization, class_name: "Organization", foreign_key: :production_organization_id,
    inverse_of: :production_organization, dependent: :restrict_with_error
  has_one :deletion_request, class_name: "OrganizationDeletionRequest", inverse_of: :organization

  has_many :invoice_custom_sections
  has_many :manual_invoice_custom_sections, -> { where(section_type: "manual") }, class_name: "InvoiceCustomSection"
  has_many :system_generated_invoice_custom_sections, -> { where(section_type: "system_generated") }, class_name: "InvoiceCustomSection"

  has_many :billing_pauses, class_name: "OrganizationBillingPause"

  has_one_attached :logo

  # The clocks that start new billing (orders, pending activations) skip an organization pending deletion. What is still
  # live bills until `Organizations::TerminateBillingJob` ends it, so no closed period goes unbilled.
  scope :pending_deletion, -> { where.not(deletion_requested_at: nil) }
  # A production deactivated by CS, and its sandbox when the reason locks it: the billing clocks leave them out, so no
  # invoice, start, end or finalization happens until reactivation. Empty with self-serve off, like `deactivated?`.
  scope :billing_paused, -> {
    if Lago::SelfServe.enabled?
      deactivated = where(activation_status: ACTIVATION_STATUSES[:deactivated])
      locking = deactivated.where(deactivation_reason: SANDBOX_LOCKING_DEACTIVATION_REASONS)
      deactivated.or(where(production_organization_id: locking.select(:id)))
    else
      none
    end
  }
  # The billing clocks also wait for a reactivated organization until what fell due during its pause is settled.
  scope :billing_on_hold, -> {
    billing_paused.or(where(id: OrganizationBillingPause.catching_up.select(:organization_id)))
  }
  scope :without_paused_billing, -> { where.not(id: billing_on_hold.select(:id)) }
  # Nothing new starts for them: no order is executed, no pending subscription or contract is activated.
  scope :closed_to_new_billing, -> { pending_deletion.or(billing_on_hold) }
  scope :with_any_premium_integrations, ->(names) { where("premium_integrations && ARRAY[?]::varchar[]", Array.wrap(names)) }

  PREMIUM_INTEGRATIONS.each do |premium_integration|
    scope "with_#{premium_integration}_support", -> { where("? = ANY(premium_integrations)", premium_integration) }

    define_method("#{premium_integration}_enabled?") do
      License.premium? && premium_integrations.include?(premium_integration)
    end
  end

  validates :country, country_code: true, unless: -> { country.nil? }
  validates :default_currency, inclusion: {in: currency_list}
  validates :document_locale, language_code: true
  validates :email, email: true, if: :email?
  validates :invoice_footer, length: {maximum: 600}
  validates :document_number_prefix, length: {minimum: 1, maximum: 10}, on: :update
  validates :invoice_grace_period, numericality: {greater_than_or_equal_to: 0}
  validates :pagination_max_page_size, numericality: {only_integer: true, greater_than: 0}, allow_nil: true
  validates :net_payment_term, numericality: {greater_than_or_equal_to: 0}
  # Rows stored above 365 before the cap stay valid until net_payment_term changes
  validates :net_payment_term, numericality: {less_than_or_equal_to: 365}, allow_nil: true, if: :will_save_change_to_net_payment_term?
  validates :document_url_expiration_days, numericality: {only_integer: true, greater_than_or_equal_to: 30, less_than_or_equal_to: 120}
  validates :logo,
    image: {authorized_content_type: %w[image/png image/jpg image/jpeg], max_size: 800.kilobytes},
    if: :logo?
  validates :name, presence: true
  validates :timezone, timezone: true
  validates :webhook_url, url: true, allow_nil: true
  validates :finalize_zero_amount_invoice, inclusion: {in: [true, false]}
  validates :hmac_key, uniqueness: true
  validates :hmac_key, presence: true, on: :update
  validates :self_serve, inclusion: {in: [true, false]}
  validates :production_organization_id, presence: true, if: :sandbox?
  validates :production_organization_id, absence: true, if: :production?
  # The unique index is the race guard; this gives the same answer before the write.
  validates :production_organization_id, uniqueness: true, allow_nil: true,
    if: :will_save_change_to_production_organization_id?

  validate :validate_premium_integrations
  validate :validate_email_settings
  validate :validate_customer_portal_locked_fields
  validate :validate_environment_link,
    if: -> { will_save_change_to_production_organization_id? || will_save_change_to_environment? }
  validate :validate_activation_status, if: :activation_status_pending_payment_method?
  validate :validate_deactivation

  before_save :track_realtime_usage_ingestion, if: :will_save_change_to_feature_flags?
  before_create :set_hmac_key
  after_create :generate_document_number_prefix

  def self.deactivation_locks_sandbox?(reason)
    SANDBOX_LOCKING_DEACTIVATION_REASONS.include?(reason.to_s)
  end

  # Shared with the billing entities. Spaces are left out ("ab Sandbox" gives "AB-4321", not "AB -4321"), and the cut
  # comes after the upcase, which can lengthen a name ("ßßß" gives "SSS", not "SSSSSS").
  def self.document_number_prefix_for(name, id)
    "#{name.first(3).gsub(/[[:space:]]/, "").upcase.first(3)}-#{id.last(4).upcase}"
  end

  # Product catalog (billing v2) is a rollout feature flag, not a license-gated
  # premium integration: it is available to any organization, premium or not.
  def product_catalog_enabled?
    feature_flag_enabled?(:product_catalog)
  end

  # Whether this organization's events go to the product events topic, and so to the
  # product ClickHouse tables. Without the topic, a product catalog organization keeps
  # the subscription pipeline.
  def product_events_pipeline?
    product_catalog_enabled? && ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"].present?
  end

  def catalog_wallets_enabled?
    feature_flag_enabled?(:catalog_wallets)
  end

  def account_tree_enabled?
    feature_flag_enabled?(:account_tree)
  end

  def x402_payments_enabled?
    License.premium? && feature_flag_enabled?(:x402_payments)
  end

  def using_lifetime_usage?
    lifetime_usage_enabled? || progressive_billing_enabled?
  end

  def logo_url
    return if logo.blank?

    Rails.application.routes.url_helpers.rails_blob_url(logo, host: ENV["LAGO_API_URL"])
  end

  def base64_logo
    return if logo.blank?

    logo.blob.open do |tempfile|
      data = tempfile.read
      Base64.encode64(data)
    end
  end

  def eu_vat_eligible?
    country && LagoEuVat::Rate.country_codes.include?(country)
  end

  def payment_provider(provider)
    case provider
    when "stripe"
      stripe_payment_provider
    when "gocardless"
      gocardless_payment_provider
    when "cashfree"
      cashfree_payment_provider
    when "adyen"
      adyen_payment_provider
    end
  end

  def document_number_prefix=(value)
    super(value&.upcase)
  end

  def from_email_address
    return email if from_email_enabled?

    ENV["LAGO_FROM_EMAIL"]
  end

  def can_create_billing_entity?
    remaining_billing_entities > 0
  end

  # The endpoint that `webhook_url` reads and writes. Ruby side so a preloaded association is reused.
  def default_webhook_endpoint
    webhook_endpoints.min_by(&:id)
  end

  # What "Retry all" retries.
  def failed_tax_invoices_count
    invoices.retryable_in_batch.joins(:error_details).where(error_details: {error_code: "tax_error"}).count
  end

  # This field used to be on organization, but as we're migrating this data to the billing entity, it should be taken from the billing_entity
  def default_currency
    return default_billing_entity.default_currency if default_billing_entity

    super
  end

  # This field used to be on organization, but as we're migrating this data to the billing entity, it should be taken from the billing_entity
  def timezone
    return default_billing_entity.timezone if default_billing_entity

    super
  end

  def postgres_events_store?
    !clickhouse_events_store?
  end

  def events_store
    clickhouse_events_store? ? EVENTS_STORES[:clickhouse] : EVENTS_STORES[:postgres]
  end

  # This is added to have a common interface for all organization-related models to access the organization.
  def organization
    self
  end

  def maximum_wallets_per_customer
    max_wallets if events_targeting_wallets_enabled?
  end

  # With self-serve off, every organization answers as a standalone production one, sandboxes included.
  def effective_environment
    Lago::SelfServe.enabled? ? environment : ENVIRONMENTS[:production]
  end

  # With self-serve off, every organization counts as active, as the GraphQL environment fields answer production.
  # Everything that shows or enforces the status reads this, never the column, so the UI and the API agree.
  def effective_activation_status
    Lago::SelfServe.enabled? ? activation_status : ACTIVATION_STATUSES[:active]
  end

  def awaiting_payment_method?
    effective_activation_status == ACTIVATION_STATUSES[:pending_payment_method]
  end

  # Set on a production and its sandbox by the deletion request, so the REST gate reads it from the API key cache.
  # The request itself is the organization's `deletion_request`, kept on the production only.
  def pending_deletion?
    deletion_requested_at.present?
  end

  # Deactivated by CS. A sandbox never is: it is locked through its production instead, see `sandbox_locked?`.
  def deactivated?
    effective_activation_status == ACTIVATION_STATUSES[:deactivated]
  end

  # The answer of `sandbox_locked?` kept in the API key cache. Set only by `ApiKeys::CacheService` on the copy it
  # returns, so the REST gate does not read the production organization from the database on each request.
  attr_accessor :cached_sandbox_lock

  # A sandbox whose production was deactivated for a reason that locks the sandbox too.
  def sandbox_locked?
    return false unless Lago::SelfServe.enabled? && sandbox?
    return cached_sandbox_lock unless cached_sandbox_lock.nil?

    production = production_organization
    production.present? && production.deactivated? && self.class.deactivation_locks_sandbox?(production.deactivation_reason)
  end

  # Matches the `billing_paused` scope, for the services that bill one organization.
  def billing_paused?
    deactivated? || sandbox_locked?
  end

  # Matches the `billing_on_hold` scope, for the services that bill recurring periods.
  def billing_on_hold?
    billing_paused? || billing_pauses.catching_up.exists?
  end

  # Not waiting for a payment method, not deactivated, and not a locked sandbox. The REST gate reads the three apart to
  # answer a code for each; the other gates switch to it in a follow-up.
  def open?
    !awaiting_payment_method? && !deactivated? && !sandbox_locked?
  end

  private

  # NOTE: After creating an organization, default document_number_prefix needs to be generated.
  # Example of expected format is ORG-4321.
  def generate_document_number_prefix
    update!(document_number_prefix: self.class.document_number_prefix_for(name, id))
  end

  def validate_email_settings
    return if email_settings.all? { |v| EMAIL_SETTINGS.include?(v) }

    errors.add(:email_settings, :unsupported_value)
  end

  def validate_customer_portal_locked_fields
    return errors.add(:customer_portal_locked_fields, "value_is_mandatory") if customer_portal_locked_fields.nil?
    return if customer_portal_locked_fields.all? { |v| CUSTOMER_PORTAL_FIELDS.include?(v) }

    errors.add(:customer_portal_locked_fields, :unsupported_value)
  end

  def validate_premium_integrations
    return if premium_integrations.all? { |v| PREMIUM_INTEGRATIONS.include?(v) }

    errors.add(:premium_integrations, :inclusion, value: premium_integrations)
  end

  # A sandbox belongs to an existing production organization, never to itself or to another sandbox, and owns no
  # sandbox. A missing one is refused here, or saving would raise on the foreign key.
  def validate_environment_link
    if production_organization_id.present? &&
        (production_organization_id == id || production_organization.nil? || production_organization.sandbox?)
      errors.add(:production_organization_id, :invalid)
    end

    errors.add(:environment, :invalid) if sandbox? && persisted? && sandbox_organization.present?
  end

  # Mirrors check_organizations_on_activation_status: only a self-serve production organization can wait for a
  # payment method.
  def validate_activation_status
    errors.add(:activation_status, :invalid) unless self_serve? && production?
  end

  # The pipeline reads the flag when it processes an event, so the buckets miss everything sent before it was added.
  # Serving is opened separately: adding the flag back must not serve the gap. A serving date saved along with the flag
  # is kept, as RealtimeUsage.covers? never serves before the ingestion is an hour old.
  def track_realtime_usage_ingestion
    was_ingesting, ingesting = feature_flags_change_to_be_saved.map { Array(it).include?("realtime_usage") }
    return if was_ingesting == ingesting

    self.realtime_usage_ingestion_started_at = ingesting ? Time.current : nil
    self.realtime_usage_serving_starts_at = nil unless ingesting && will_save_change_to_realtime_usage_serving_starts_at?
  end

  # Mirrors check_organizations_on_activation_status and check_organizations_on_deactivation.
  def validate_deactivation
    if activation_status_deactivated?
      errors.add(:activation_status, :invalid) unless production?
      errors.add(:deactivation_reason, :blank) if deactivation_reason.nil?
      errors.add(:deactivated_at, :blank) if deactivated_at.nil?
      errors.add(:deactivation_note, :blank) if deactivated_for_other? && deactivation_note.blank?
      if deactivation_note && deactivation_note.length > DEACTIVATION_NOTE_MAX_LENGTH
        errors.add(:deactivation_note, :too_long, count: DEACTIVATION_NOTE_MAX_LENGTH)
      end
    elsif deactivation_reason || deactivation_note || deactivated_at || deactivated_by_user_id
      errors.add(:activation_status, :invalid)
    end
  end

  def set_hmac_key
    loop do
      self.hmac_key = SecureRandom.uuid
      break unless self.class.exists?(hmac_key:)
    end
  end

  def remaining_billing_entities
    return MULTI_ENTITIES_MAX[:enterprise] if multi_entities_enterprise_enabled?
    return MULTI_ENTITIES_MAX[:pro] - billing_entities.active.count if multi_entities_pro_enabled?

    MULTI_ENTITIES_MAX[:default] - billing_entities.active.count
  end
end

# == Schema Information
#
# Table name: organizations
# Database name: primary
#
#  id                                  :uuid             not null, primary key
#  activation_status                   :enum             default("active"), not null
#  address_line1                       :string
#  address_line2                       :string
#  api_key                             :string
#  audit_logs_period                   :integer          default(30)
#  authentication_methods              :string           default(["email_password", "google_oauth"]), not null, is an Array
#  city                                :string
#  clickhouse_events_store             :boolean          default(FALSE), not null
#  country                             :string
#  custom_aggregation                  :boolean          default(FALSE)
#  customer_portal_locked_fields       :string           default(["country", "zipcode", "tax_identification_number"]), not null, is an Array
#  deactivated_at                      :datetime
#  deactivation_note                   :text
#  deactivation_reason                 :enum
#  default_currency                    :string           default("USD"), not null
#  deletion_requested_at               :datetime
#  document_locale                     :string           default("en"), not null
#  document_number_prefix              :string
#  document_numbering                  :integer          default("per_customer"), not null
#  document_url_expiration_days        :integer          default(30), not null
#  email                               :string
#  email_settings                      :string           default([]), not null, is an Array
#  environment                         :enum             default("production"), not null
#  eu_tax_management                   :boolean          default(FALSE)
#  feature_flags                       :string           default([]), not null, is an Array
#  finalize_zero_amount_invoice        :boolean          default(TRUE), not null
#  hmac_key                            :string           not null
#  invoice_footer                      :text
#  invoice_grace_period                :integer          default(0), not null
#  legal_name                          :string
#  legal_number                        :string
#  logo                                :string
#  max_wallets                         :integer
#  name                                :string           not null
#  net_payment_term                    :integer          default(0), not null
#  pagination_max_page_size            :integer
#  premium_integrations                :string           default([]), not null, is an Array
#  realtime_usage_ingestion_started_at :datetime
#  realtime_usage_serving_starts_at    :datetime
#  self_serve                          :boolean          default(FALSE), not null
#  slug                                :string           not null
#  state                               :string
#  tax_identification_number           :string
#  timezone                            :string           default("UTC"), not null
#  vat_rate                            :float            default(0.0), not null
#  webhook_url                         :string
#  zipcode                             :string
#  created_at                          :datetime         not null
#  updated_at                          :datetime         not null
#  deactivated_by_user_id              :uuid
#  production_organization_id          :uuid
#
# Indexes
#
#  index_organizations_on_api_key                     (api_key) UNIQUE
#  index_organizations_on_deactivated_by_user_id      (deactivated_by_user_id)
#  index_organizations_on_hmac_key                    (hmac_key) UNIQUE
#  index_organizations_on_production_organization_id  (production_organization_id) UNIQUE
#  index_organizations_on_slug                        (slug) UNIQUE
#
# Foreign Keys
#
#  fk_rails_...  (deactivated_by_user_id => users.id) ON DELETE => nullify
#  fk_rails_...  (production_organization_id => organizations.id)
#
