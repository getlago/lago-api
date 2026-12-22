# frozen_string_literal: true

class Customer < ApplicationRecord
  include BillingPausable
  include PaperTrailTraceable
  include Sequenced
  include Currencies
  include CustomerTimezone
  include OrganizationTimezone
  include BillingEntityTimezone
  include Discard::Model
  include NullByteSanitizable

  FINALIZE_ZERO_AMOUNT_INVOICE_OPTIONS = [
    :inherit,
    :skip,
    :finalize
  ].freeze

  CUSTOMER_TYPES = {
    company: "company",
    individual: "individual"
  }.freeze

  ACCOUNT_TYPES = {
    customer: "customer",
    partner: "partner"
  }.freeze

  SUBSCRIPTION_INVOICE_ISSUING_DATE_ANCHORS = {
    current_period_end: "current_period_end",
    next_period_start: "next_period_start"
  }.freeze

  SUBSCRIPTION_INVOICE_ISSUING_DATE_ADJUSTMENTS = {
    keep_anchor: "keep_anchor",
    align_with_finalization_date: "align_with_finalization_date"
  }.freeze

  SEARCHABLE_CUSTOMER_FIELDS = %w[
    name
    firstname
    lastname
    legal_name
    external_id
    email
  ].freeze

  PAYMENT_PROVIDERS = %w[stripe gocardless cashfree adyen flutterwave moneyhash whop].freeze

  BILLING_ADDRESS_FIELDS = %i[
    address_line1 address_line2 city zipcode state country
  ].freeze

  SHIPPING_ADDRESS_FIELDS = %i[
    shipping_address_line1 shipping_address_line2 shipping_city
    shipping_zipcode shipping_state shipping_country
  ].freeze

  ADDRESS_FIELDS = (BILLING_ADDRESS_FIELDS + SHIPPING_ADDRESS_FIELDS).freeze

  self.discard_column = :deleted_at

  attribute :finalize_zero_amount_invoice, :integer
  attribute :customer_type, :string
  attribute :account_type, :string

  enum :finalize_zero_amount_invoice, FINALIZE_ZERO_AMOUNT_INVOICE_OPTIONS, prefix: :finalize_zero_amount_invoice
  enum :customer_type, CUSTOMER_TYPES, prefix: :customer_type, validate: {allow_nil: true}
  enum :account_type, ACCOUNT_TYPES, suffix: :account, validate: true

  enum :subscription_invoice_issuing_date_anchor, SUBSCRIPTION_INVOICE_ISSUING_DATE_ANCHORS, prefix: true, validate: {allow_nil: true}
  enum :subscription_invoice_issuing_date_adjustment, SUBSCRIPTION_INVOICE_ISSUING_DATE_ADJUSTMENTS, prefix: true, validate: {allow_nil: true}

  attr_readonly :x402_agent_address

  sequenced scope: ->(customer) { customer.organization.customers.with_discarded },
    lock_key: ->(customer) { customer.organization_id }

  # NOTE: Null byte injection. Prevent 500 errors (ArgumentError: string contains null byte).
  # Address fields keep the historical blank -> nil behavior; identity/free-text
  # fields are only stripped so existing empty-string values are preserved.
  sanitize_null_bytes(*ADDRESS_FIELDS, blank_to_nil: true)
  sanitize_null_bytes :name, :firstname, :lastname, :legal_name, :legal_number,
    :phone, :url, :logo_url, :tax_identification_number

  normalizes :email, with: ->(email) { EmailSanitizer.call(email) }

  belongs_to :organization
  belongs_to :billing_entity, optional: true
  belongs_to :applied_dunning_campaign, optional: true, class_name: "DunningCampaign"

  has_many :subscriptions
  has_many :contracts
  has_many :events
  has_many :invoices
  has_many :billing_operations
  has_many :applied_coupons
  has_many :metadata, class_name: "Metadata::CustomerMetadata", dependent: :destroy
  has_many :coupons, through: :applied_coupons
  has_many :credit_notes
  has_many :applied_add_ons
  has_many :add_ons, through: :applied_add_ons
  has_many :daily_usages
  has_many :quotes
  has_many :order_forms
  has_many :orders
  has_many :wallets
  has_many :wallet_transactions, through: :wallets
  has_many :catalog_wallets
  has_many :payment_provider_customers,
    class_name: "PaymentProviderCustomers::BaseCustomer",
    dependent: :destroy
  has_many :payment_methods, dependent: :destroy
  has_many :payment_requests, dependent: :destroy
  has_many :quantified_events
  has_many :usage_attribution_values
  has_many :integration_customers,
    class_name: "IntegrationCustomers::BaseCustomer",
    dependent: :destroy

  has_many :applied_taxes, class_name: "Customer::AppliedTax", dependent: :destroy
  has_many :taxes, through: :applied_taxes
  has_many :error_details, as: :owner, dependent: :destroy

  has_many :applied_invoice_custom_sections,
    class_name: "Customer::AppliedInvoiceCustomSection",
    dependent: :destroy
  has_many :selected_invoice_custom_sections, through: :applied_invoice_custom_sections, source: :invoice_custom_section
  has_many :manual_selected_invoice_custom_sections,
    -> { where(section_type: :manual) },
    through: :applied_invoice_custom_sections,
    source: :invoice_custom_section
  has_many :system_generated_invoice_custom_sections,
    -> { where(section_type: :system_generated) },
    through: :applied_invoice_custom_sections,
    source: :invoice_custom_section

  has_many :activity_logs,
    -> { order(logged_at: :desc) },
    class_name: "Clickhouse::ActivityLog",
    foreign_key: :external_customer_id,
    primary_key: :external_id

  has_one :stripe_customer, class_name: "PaymentProviderCustomers::StripeCustomer"
  has_one :gocardless_customer, class_name: "PaymentProviderCustomers::GocardlessCustomer"
  has_one :cashfree_customer, class_name: "PaymentProviderCustomers::CashfreeCustomer"
  has_one :adyen_customer, class_name: "PaymentProviderCustomers::AdyenCustomer"
  has_one :flutterwave_customer, class_name: "PaymentProviderCustomers::FlutterwaveCustomer"
  has_one :moneyhash_customer, class_name: "PaymentProviderCustomers::MoneyhashCustomer"
  has_one :whop_customer, class_name: "PaymentProviderCustomers::WhopCustomer"
  has_one :anrok_customer, -> { order(:created_at, :id) }, class_name: "IntegrationCustomers::AnrokCustomer"
  has_one :avalara_customer, -> { order(:created_at, :id) }, class_name: "IntegrationCustomers::AvalaraCustomer"
  has_one :fonoa_customer, -> { order(:created_at, :id) }, class_name: "IntegrationCustomers::FonoaCustomer"
  has_one :netsuite_customer, -> { order(:created_at, :id) }, class_name: "IntegrationCustomers::NetsuiteCustomer"
  has_one :xero_customer, -> { order(:created_at, :id) }, class_name: "IntegrationCustomers::XeroCustomer"
  has_one :quickbooks_customer, -> { order(:created_at, :id) }, class_name: "IntegrationCustomers::QuickbooksCustomer"
  has_one :hubspot_customer, -> { order(:created_at, :id) }, class_name: "IntegrationCustomers::HubspotCustomer"
  has_one :salesforce_customer, -> { order(:created_at, :id) }, class_name: "IntegrationCustomers::SalesforceCustomer"

  has_one :default_payment_method, -> { where(is_default: true) }, class_name: "PaymentMethod"
  has_one :pending_vies_check

  delegate :default_currency, to: :organization, prefix: true

  default_scope -> { kept }
  scope :awaiting_wallet_refresh, -> { where(awaiting_wallet_refresh: true) }
  scope :by_x402_agent_address, ->(address) {
    family = X402::Network.family_of_address(address)

    if family
      where(x402_agent_address: X402::Network.normalize_address(address, family:))
    else
      none
    end
  }
  scope :with_active_wallets, -> { joins(:wallets).where(wallets: {status: :active}) }

  scope :with_due_billing_operations, ->(timestamp, operations: BillingOperation.processable) {
    joins(contracts: {applied_rate_cards: :billing_operations})
      .merge(operations.due_for_processing(timestamp))
      .merge(Contract.eligible_for_billing(timestamp))
      .where("contracts.organization_id = customers.organization_id AND contract_rate_cards.organization_id = customers.organization_id")
      .where("billing_operations.organization_id = customers.organization_id AND billing_operations.customer_id = customers.id")
      .distinct
  }

  scope :falling_back_to_default_dunning_campaign, -> {
    where(applied_dunning_campaign_id: nil, exclude_from_dunning_campaign: false)
  }

  scope :without_tax_errors, -> {
    tax_error_code = ErrorDetail.error_codes[:tax_error]

    joins(sanitize_sql_array([
      'LEFT OUTER JOIN "error_details" ON "error_details"."owner_id" = "customers"."id"
        AND "error_details"."owner_type" = \'Customer\'
        AND "error_details"."error_code" = ?
        AND "error_details"."deleted_at" IS NULL', tax_error_code
    ]))
      .where('"error_details"."owner_id" IS NULL')
  }

  validates :country, :shipping_country, country_code: true, allow_nil: true
  validates :document_locale, language_code: true, unless: -> { document_locale.nil? }
  validates :currency, inclusion: {in: currency_list}, allow_nil: true
  validates :name, length: {maximum: 255}, if: :name_changed?
  validates :firstname, length: {maximum: 255}, if: :firstname_changed?
  validates :lastname, length: {maximum: 255}, if: :lastname_changed?
  validates :legal_name, length: {maximum: 255}, if: :legal_name_changed?
  validates :tax_identification_number, length: {maximum: 255}, if: :tax_identification_number_changed?
  validates :address_line1, length: {maximum: 500}, if: :address_line1_changed?
  validates :address_line2, length: {maximum: 500}, if: :address_line2_changed?
  validates :zipcode, length: {maximum: 255}, if: :zipcode_changed?
  validates :city, length: {maximum: 255}, if: :city_changed?
  validates :state, length: {maximum: 255}, if: :state_changed?
  validates :shipping_address_line1, length: {maximum: 500}, if: :shipping_address_line1_changed?
  validates :shipping_address_line2, length: {maximum: 500}, if: :shipping_address_line2_changed?
  validates :shipping_zipcode, length: {maximum: 255}, if: :shipping_zipcode_changed?
  validates :shipping_city, length: {maximum: 255}, if: :shipping_city_changed?
  validates :shipping_state, length: {maximum: 255}, if: :shipping_state_changed?
  validates :external_id,
    presence: true,
    uniqueness: {conditions: -> { where(deleted_at: nil) }, scope: :organization_id},
    unless: :deleted_at
  validates :invoice_grace_period, numericality: {greater_than_or_equal_to: 0}, allow_nil: true
  validates :net_payment_term, numericality: {greater_than_or_equal_to: 0}, allow_nil: true
  # Rows stored above 365 before the cap stay valid until net_payment_term changes
  validates :net_payment_term, numericality: {less_than_or_equal_to: 365}, allow_nil: true, if: :will_save_change_to_net_payment_term?
  validates :payment_provider, inclusion: {in: PAYMENT_PROVIDERS}, allow_nil: true
  validates :timezone, timezone: true, allow_nil: true
  validates :email, email: true, if: -> { email? && will_save_change_to_email? }
  validate :validate_x402_agent_address, on: :create, if: :x402_agent_address

  before_validation :normalize_x402_agent_address, on: :create
  before_save :ensure_slug

  def self.ransackable_attributes(_auth_object = nil)
    %w[id name firstname lastname legal_name external_id email]
  end

  def self.ransackable_associations(_auth_object = nil)
    []
  end

  def display_name(prefer_legal_name: true)
    names = prefer_legal_name ? [legal_name.presence || name.presence] : [name.presence]

    if firstname.present? || lastname.present?
      names << "-" if names.compact.present?
      names << firstname
      names << lastname
    end
    names.compact.join(" ")
  end

  def active_subscription
    subscriptions.active.order(started_at: :desc).first
  end

  def active_subscriptions
    subscriptions.active.order(started_at: :desc)
  end

  def applicable_timezone
    return timezone if timezone.present?

    billing_entity.timezone || "UTC"
  end

  def applicable_invoice_grace_period(billing_entity: self.billing_entity)
    return invoice_grace_period if invoice_grace_period.present?

    billing_entity.invoice_grace_period || 0
  end

  def applicable_subscription_invoice_issuing_date_anchor
    subscription_invoice_issuing_date_anchor || billing_entity.subscription_invoice_issuing_date_anchor
  end

  def applicable_subscription_invoice_issuing_date_adjustment(billing_entity: self.billing_entity)
    subscription_invoice_issuing_date_adjustment || billing_entity.subscription_invoice_issuing_date_adjustment
  end

  def applicable_net_payment_term
    return net_payment_term if net_payment_term.present?

    billing_entity.net_payment_term
  end

  # `applicable_invoice_custom_sections` includes:
  # - all manually selected (configurable) sections
  # - plus any system-generated sections
  # These are the ones that will actually appear on the invoice.
  def applicable_invoice_custom_sections
    InvoiceCustomSection.where(id: configurable_invoice_custom_sections)
      .or(InvoiceCustomSection.where(id: system_generated_invoice_custom_sections))
  end

  # `configurable_invoice_custom_sections` are manually selected sections:
  # - either directly configured on the customer
  # - or fallback to selections at the billing entity level if none on the customer
  def configurable_invoice_custom_sections
    return InvoiceCustomSection.none if skip_invoice_custom_sections?

    manual_selected_invoice_custom_sections.order(:name).presence || billing_entity.selected_invoice_custom_sections.order(:name)
  end

  def editable?
    subscriptions.none? &&
      applied_add_ons.none? &&
      invoices.none? &&
      applied_coupons.where.not(amount_currency: nil).none? &&
      wallets.none?
  end

  def vies_check_in_progress?
    return false unless billing_entity.eu_tax_management?

    pending_vies_check.present?
  end

  def preferred_document_locale
    return document_locale.to_sym if document_locale?

    billing_entity.document_locale.to_sym
  end

  def provider_customer
    case payment_provider&.to_sym
    when :stripe
      stripe_customer
    when :gocardless
      gocardless_customer
    when :cashfree
      cashfree_customer
    when :flutterwave
      flutterwave_customer
    when :adyen
      adyen_customer
    when :moneyhash
      moneyhash_customer
    when :whop
      whop_customer
    end
  end

  def shipping_address
    {
      address_line1: shipping_address_line1,
      address_line2: shipping_address_line2,
      city: shipping_city,
      zipcode: shipping_zipcode,
      state: shipping_state,
      country: shipping_country
    }
  end

  def effective_shipping_address
    {
      address_line1: shipping_address_line1.presence || address_line1,
      address_line2: shipping_address_line2.presence || address_line2,
      city: shipping_city.presence || city,
      zipcode: shipping_zipcode.presence || zipcode,
      state: shipping_state.presence || state,
      country: shipping_country.presence || country
    }
  end

  def same_billing_and_shipping_address?
    return true if shipping_address.values.all?(&:blank?)

    address_line1 == shipping_address_line1 &&
      address_line2 == shipping_address_line2 &&
      city == shipping_city &&
      zipcode == shipping_zipcode &&
      state == shipping_state &&
      country == shipping_country
  end

  def empty_billing_and_shipping_address?
    shipping_address.values.all?(&:blank?) &&
      address_line1.blank? &&
      address_line2.blank? &&
      city.blank? &&
      zipcode.blank? &&
      state.blank? &&
      country.blank?
  end

  def overdue_balance_cents(for_currency = currency)
    invoices.non_self_billed.payment_overdue.where(currency: for_currency).sum(:total_amount_cents)
  end

  def overdue_balances
    invoices.non_self_billed.payment_overdue
      .group(:currency).sum(:total_amount_cents)
  end

  def reset_dunning_campaign!
    update!(
      dunning_currency_attempts: {},
      last_dunning_campaign_attempt: 0,
      last_dunning_campaign_attempt_at: nil
    )
  end

  def reset_dunning_campaign_for_currency!(currency)
    attempts = dunning_currency_attempts.dup
    attempts[currency.to_s] = 0
    all_reset = attempts.values.all?(&:zero?)
    update!(
      dunning_currency_attempts: attempts,
      last_dunning_campaign_attempt: 0,
      last_dunning_campaign_attempt_at: (all_reset ? nil : last_dunning_campaign_attempt_at)
    )
  end

  def flag_wallets_for_refresh
    return unless wallets.active.exists?

    update!(awaiting_wallet_refresh: true)
  end

  def payment_connection(code = nil)
    return payment_provider_customers.by_code(code).first if code.present?

    payment_provider_customers.find_by(is_default: true)
  end

  def integration_connection(category, code = nil)
    if code.present?
      integration_customers.find_by(category:, code:)
    else
      integration_customers.find_by(category:, is_default: true)
    end
  end

  # The provider named by payment_provider and payment_provider_code. It collects the documents that have no
  # payment connection snapshot, which is every document of an organization without multi_connection.
  def legacy_payment_provider
    lookup = PaymentProviders::FindService.call(
      organization_id:,
      code: payment_provider_code,
      payment_provider_type: payment_provider
    )
    return if lookup.error&.code == "payment_provider_not_found"

    lookup.raise_if_error!.payment_provider
  end

  def legacy_payment_provider_customer
    payment_provider_customers.find_by(payment_provider_id: legacy_payment_provider&.id)
  end

  def payment_connection_status
    connection = payment_connection

    if connection.nil?
      PaymentProviderCustomers::BaseCustomer::CONNECTION_STATUSES[:not_connected]
    elsif connection.manual?
      PaymentProviderCustomers::BaseCustomer::CONNECTION_STATUSES[:manual]
    else
      PaymentProviderCustomers::BaseCustomer::CONNECTION_STATUSES[:connected]
    end
  end

  def default_connection(category)
    connections_for(category).detect(&:is_default?)
  end

  def connections_for(category)
    if category.to_s == BillingObjectConnection::CATEGORIES[:payment]
      payment_provider_customers.to_a
    else
      integration_customers.select { it.category == category.to_s }
    end
  end

  def connection_snapshot
    BillingObjectConnection::CATEGORIES.values.each_with_object({}) do |category, snapshot|
      connection = default_connection(category)
      snapshot[category] = connection if connection
    end
  end

  def legacy_crm_customer(type)
    integration_customers.where(type: type.name).order(:created_at, :id).first
  end

  def legacy_accounting_customer
    integration_customers.accounting_kind.order(:created_at, :id).first
  end

  def legacy_tax_customer
    anrok_customer || avalara_customer || fonoa_customer
  end

  def address_changed?
    ADDRESS_FIELDS.any? { |field| send(:"#{field}_changed?") }
  end

  private

  def ensure_slug
    return if slug.present?

    formatted_sequential_id = format("%03d", sequential_id)

    self.slug = "#{organization.document_number_prefix}-#{formatted_sequential_id}"
  end

  def normalize_x402_agent_address
    family = X402::Network.family_of_address(x402_agent_address)

    if family
      self.x402_agent_address = X402::Network.normalize_address(x402_agent_address, family:)
    end
  end

  def validate_x402_agent_address
    family = X402::Network.family_of_address(x402_agent_address)

    if family.nil? || !X402::Network.valid_address?(x402_agent_address, family:)
      errors.add(:x402_agent_address, :invalid_format)
    end
  end
end

# == Schema Information
#
# Table name: customers
# Database name: primary
#
#  id                                           :uuid             not null, primary key
#  account_type                                 :enum             default("customer"), not null
#  address_line1                                :string
#  address_line2                                :string
#  awaiting_wallet_refresh                      :boolean          default(FALSE), not null
#  city                                         :string
#  country                                      :string
#  currency                                     :string
#  customer_type                                :enum
#  deleted_at                                   :datetime
#  document_locale                              :string
#  dunning_currency_attempts                    :jsonb            not null
#  email                                        :string
#  exclude_from_dunning_campaign                :boolean          default(FALSE), not null
#  finalize_zero_amount_invoice                 :integer          default("inherit"), not null
#  firstname                                    :string
#  invoice_grace_period                         :integer
#  last_dunning_campaign_attempt                :integer          default(0), not null
#  last_dunning_campaign_attempt_at             :datetime
#  lastname                                     :string
#  legal_name                                   :string
#  legal_number                                 :string
#  logo_url                                     :string
#  name                                         :string
#  net_payment_term                             :integer
#  payment_provider                             :string
#  payment_provider_code                        :string
#  payment_receipt_counter                      :bigint           default(0), not null
#  payment_term                                 :jsonb
#  phone                                        :string
#  shipping_address_line1                       :string
#  shipping_address_line2                       :string
#  shipping_city                                :string
#  shipping_country                             :string
#  shipping_state                               :string
#  shipping_zipcode                             :string
#  skip_invoice_custom_sections                 :boolean          default(FALSE), not null
#  slug                                         :string
#  state                                        :string
#  subscription_invoice_issuing_date_adjustment :enum
#  subscription_invoice_issuing_date_anchor     :enum
#  tax_identification_number                    :string
#  timezone                                     :string
#  url                                          :string
#  vat_rate                                     :float
#  x402_agent_address                           :string
#  zipcode                                      :string
#  created_at                                   :datetime         not null
#  updated_at                                   :datetime         not null
#  applied_dunning_campaign_id                  :uuid
#  billing_entity_id                            :uuid             not null
#  external_id                                  :string           not null
#  external_salesforce_id                       :string
#  organization_id                              :uuid             not null
#  sequential_id                                :bigint
#
# Indexes
#
#  index_customers_by_cursor                                    (organization_id,created_at DESC,id)
#  index_customers_on_account_type                              (account_type)
#  index_customers_on_applied_dunning_campaign_id               (applied_dunning_campaign_id)
#  index_customers_on_awaiting_wallet_refresh                   (awaiting_wallet_refresh)
#  index_customers_on_billing_entity_id                         (billing_entity_id)
#  index_customers_on_deleted_at                                (deleted_at)
#  index_customers_on_external_id                               (organization_id,external_id)
#  index_customers_on_external_id_and_organization_id           (external_id,organization_id) UNIQUE WHERE (deleted_at IS NULL)
#  index_customers_on_org_id_and_sequential_id_unique           (organization_id,sequential_id) UNIQUE WHERE (sequential_id IS NOT NULL)
#  index_customers_on_organization_id_and_x402_agent_address    (organization_id,x402_agent_address) UNIQUE WHERE ((deleted_at IS NULL) AND (x402_agent_address IS NOT NULL))
#  index_customers_on_organization_id_email_gin_trgm_ops        (organization_id,email) WHERE (deleted_at IS NULL) USING gin
#  index_customers_on_organization_id_external_id_gin_trgm_ops  (organization_id,external_id) WHERE (deleted_at IS NULL) USING gin
#  index_customers_on_organization_id_firstname_gin_trgm_ops    (organization_id,firstname) WHERE (deleted_at IS NULL) USING gin
#  index_customers_on_organization_id_kept                      (organization_id) WHERE (deleted_at IS NULL)
#  index_customers_on_organization_id_lastname_gin_trgm_ops     (organization_id,lastname) WHERE (deleted_at IS NULL) USING gin
#  index_customers_on_organization_id_legal_name_gin_trgm_ops   (organization_id,legal_name) WHERE (deleted_at IS NULL) USING gin
#  index_customers_on_organization_id_name_gin_trgm_ops         (organization_id,name) WHERE (deleted_at IS NULL) USING gin
#  index_customers_on_sequential_id                             (sequential_id)
#
# Foreign Keys
#
#  fk_rails_...  (applied_dunning_campaign_id => dunning_campaigns.id)
#  fk_rails_...  (billing_entity_id => billing_entities.id)
#  fk_rails_...  (organization_id => organizations.id)
#
