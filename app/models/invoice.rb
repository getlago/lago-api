# frozen_string_literal: true

class Invoice < ApplicationRecord
  include BillingPausable
  include PreloadableAggregations

  include AASM
  include PaperTrailTraceable
  include Sequenced
  include RansackUuidSearch
  include HasPurchaseOrderNumber
  include ExpiringDocumentUrl

  CREDIT_NOTES_MIN_VERSION = 2
  COUPON_BEFORE_VAT_VERSION = 3
  TAX_INVOICE_LABEL_COUNTRIES = %w[AU AE NZ ID SG].freeze

  INVOICE_TYPES = %i[subscription add_on credit one_off advance_charges progressive_billing contract credit_purchase].freeze
  PAYMENT_STATUS = %i[pending succeeded failed].freeze
  TAX_STATUSES = {
    pending: "pending",
    succeeded: "succeeded",
    failed: "failed"
  }.freeze
  PROGRESSIVE_BILLING_TRIGGERS = {
    usage_threshold: "usage_threshold",
    wallet_expiration: "wallet_expiration"
  }.freeze

  VISIBLE_STATUS = {draft: 0, finalized: 1, voided: 2, failed: 4, pending: 7}.freeze
  INVISIBLE_STATUS = {generating: 3, open: 5, closed: 6, deleted: 8}.freeze
  MANUALLY_PAYABLE_INVOICE_STATUS = %i[finalized open].freeze
  STATUS = VISIBLE_STATUS.merge(INVISIBLE_STATUS).freeze
  GENERATED_INVOICE_STATUSES = %w[finalized closed].freeze

  self.ignored_columns += [:negative_amount_cents] # TODO: remove when negative_amount_cents is removed from the database

  attribute :tax_status, :string
  attribute :progressive_billing_trigger, :string

  enum :invoice_type, INVOICE_TYPES
  enum :payment_status, PAYMENT_STATUS, prefix: :payment
  enum :status, STATUS

  enum :tax_status, TAX_STATUSES, prefix: :tax

  enum :progressive_billing_trigger, PROGRESSIVE_BILLING_TRIGGERS, prefix: :triggered_by, validate: {allow_nil: true}

  aasm column: "status", timestamps: true do
    state :generating
    state :draft
    state :open
    state :finalized
    state :voided
    state :failed
    state :closed
    state :pending
    state :deleted

    event :finalize do
      transitions from: :draft, to: :finalized
    end

    event :mark_as_deleted do
      transitions from: :draft, to: :deleted
    end

    event :void do
      transitions from: :finalized, to: :voided, after: :handle_void_transition!
    end
  end

  expiring_document_urls :file, :xml_file

  monetize :coupons_amount_cents,
    :credit_notes_amount_cents,
    :fees_amount_cents,
    :prepaid_credit_before_tax_amount_cents,
    :prepaid_credit_after_tax_amount_cents,
    :prepaid_credit_amount_cents,
    :progressive_billing_credit_amount_cents,
    :sub_total_excluding_taxes_amount_cents,
    :sub_total_including_taxes_amount_cents,
    :total_amount_cents,
    :total_paid_amount_cents,
    :taxes_amount_cents,
    with_model_currency: :currency

  # NOTE: Readonly fields
  monetize :charge_amount_cents,
    :subscription_amount_cents,
    :total_due_amount_cents,
    disable_validation: true,
    allow_nil: true,
    with_model_currency: :currency

  # NOTE: Prepaid credit breakdown - nil for historical invoices
  monetize :prepaid_granted_credit_amount_cents,
    :prepaid_purchased_credit_amount_cents,
    disable_validation: true,
    allow_nil: true,
    with_model_currency: :currency

  sequenced scope: ->(invoice) { invoice.customer.invoices.where(billing_entity_id: invoice.billing_entity_id) },
    lock_key: ->(invoice) { "#{invoice.customer_id}-#{invoice.billing_entity_id}" }

  belongs_to :customer, -> { with_discarded }
  belongs_to :organization
  belongs_to :billing_entity, optional: true
  belongs_to :payment_method, optional: true
  belongs_to :x402_connection, class_name: "X402::Connection", optional: true

  has_many :fees
  has_many :contract_fees, -> { where.not(contract_id: nil) }, class_name: "Fee"
  has_many :catalog_fees, -> { where(fee_type: %i[product credit_purchase]) }, class_name: "Fee"
  has_many :credits
  has_many :wallet_transactions
  has_one :purchased_catalog_wallet_transaction,
    -> { inbound.where(purchase_amount_cents: 1..) },
    class_name: "CatalogWalletTransaction",
    inverse_of: :invoice
  has_many :invoice_subscriptions
  has_many :billing_operations
  has_many :contracts, -> { distinct }, through: :contract_fees
  has_many :subscriptions, through: :invoice_subscriptions
  has_many :plans, through: :subscriptions
  has_many :metadata, class_name: "Metadata::InvoiceMetadata", dependent: :destroy
  has_many :credit_notes
  has_many :invoice_connections, dependent: :destroy
  has_one :payment_connection, -> { where(category: :payment) }, class_name: "InvoiceConnection"
  has_one :tax_connection, -> { where(category: :tax) }, class_name: "InvoiceConnection"
  has_one :accounting_connection, -> { where(category: :accounting) }, class_name: "InvoiceConnection"
  has_one :crm_connection, -> { where(category: :crm) }, class_name: "InvoiceConnection"
  has_many :progressive_billing_credits, class_name: "Credit", foreign_key: :progressive_billing_invoice_id
  has_many :invoice_settlements, foreign_key: :target_invoice_id
  has_many :x402_settlements, class_name: "X402::Settlement", inverse_of: :invoice

  has_many :applied_taxes, class_name: "Invoice::AppliedTax", dependent: :destroy
  has_many :taxes, through: :applied_taxes
  has_many :integration_resources, as: :syncable
  has_many :error_details, as: :owner, dependent: :destroy

  has_many :applied_payment_requests, class_name: "PaymentRequest::AppliedInvoice"
  has_many :payment_requests, through: :applied_payment_requests
  has_many :payments, as: :payable
  has_many :payment_receipts, through: :payments
  has_many :customer_payments, -> { where.not(customer_id: nil).order(updated_at: :desc) }, class_name: "Payment", as: :payable

  has_many :applied_usage_thresholds
  has_one :applied_wallet_expiration
  has_many :usage_thresholds, through: :applied_usage_thresholds
  has_many :applied_invoice_custom_sections
  has_one :regenerated_invoice, class_name: "Invoice", foreign_key: :voided_invoice_id

  has_many :activity_logs,
    -> { order(logged_at: :desc) },
    class_name: "Clickhouse::ActivityLog",
    as: :resource

  has_one_attached :file
  has_one_attached :xml_file

  scope :visible, -> { where(status: VISIBLE_STATUS.keys) }
  scope :invisible, -> { where(status: INVISIBLE_STATUS.keys) }
  scope :with_generated_number, -> { where(status: %w[finalized voided]) }
  scope :ready_to_be_refreshed, -> { draft.where(ready_to_be_refreshed: true) }
  # A failed credit purchase is retried by hand only.
  scope :retryable_in_batch, -> { failed.where.not(invoice_type: :credit_purchase) }
  scope :ready_to_be_finalized, -> { draft.where("COALESCE(expected_finalization_date, issuing_date) <= ?", Time.current.to_date) }

  scope :created_before,
    lambda { |invoice|
      where.not(id: invoice.id)
        .where("invoices.created_at < ?", invoice.created_at)
    }

  scope :payment_overdue, -> { where(payment_overdue: true) }

  scope :with_active_subscriptions, -> {
    joins(:subscriptions)
      .where(subscriptions: {status: "active"})
      .distinct
  }

  scope :with_active_contracts, -> {
    joins(:contracts)
      .where(contracts: {status: Contract::BILLABLE_STATUSES})
      .distinct
  }

  # A correlated EXISTS, so that a list only probes the fees of the invoices it walks: an
  # `IN` under the `OR` would read the catalog fees of every organization.
  scope :product_catalog, -> {
    where(invoice_type: %i[contract credit_purchase])
      .or(where(Fee.where(Fee.arel_table[:invoice_id].eq(arel_table[:id])).where.not(contract_id: nil).arel.exists))
  }

  scope :self_billed, -> { where(self_billed: true) }
  scope :non_self_billed, -> { where(self_billed: false) }

  preloadable_aggregation :offset_amount_cents do |ids|
    CreditNote.where(invoice_id: ids).finalized.group(:invoice_id).sum(:offset_amount_cents)
  end

  preloadable_aggregation :refunded_amount_cents do |ids|
    CreditNote.where(invoice_id: ids).group(:invoice_id).sum(:refund_amount_cents)
  end

  # For each requested id, check existence without re-scanning the invoices
  # table: unnest feeds the ids straight into a correlated EXISTS that stops at
  # the first non-voided credit note.
  preloadable_aggregation :has_non_voided_credit_notes?, default: false do |ids|
    sql = sanitize_sql_array([<<~SQL.squish, ids, CreditNote.credit_statuses[:voided]])
      SELECT invoice_ids.id
      FROM unnest(ARRAY[?]::uuid[]) AS invoice_ids(id)
      WHERE EXISTS (
        SELECT 1 FROM credit_notes
        WHERE credit_notes.invoice_id = invoice_ids.id AND credit_notes.credit_status <> ?
      )
    SQL
    connection.select_values(sql).index_with(true)
  end

  preloadable_associated_aggregation :fees, :credited_amount_cents

  validates :issuing_date, :currency, presence: true
  validates :timezone, timezone: true, allow_nil: true
  validates :total_amount_cents, numericality: {greater_than_or_equal_to: 0}
  validates :payment_dispute_lost_at, absence: true, unless: :payment_dispute_losable?
  validate :validate_x402_connection_organization, if: :x402_connection_id_changed?

  before_save :ensure_billing_entity_sequential_id, if: -> { billing_entity&.per_billing_entity? && !self_billed? }
  before_save :ensure_number
  before_save :set_finalized_at, if: -> { status_changed_to_finalized? }

  def self.ransackable_attributes(_ = nil)
    %w[id number]
  end

  def self.ransackable_associations(_ = nil)
    %w[customer]
  end

  # A catch-up renewal is periodic too, but its billing day predates processing.
  def self.recurring_contract?(operations, at:, timezone:)
    operations.any? do |operation|
      operation.periodic_continuation? &&
        (operation.processed_at || at).in_time_zone(timezone).all_day.cover?(operation.billing_at)
    end
  end

  def payment_invoices
    Invoice.where(id: id)
  end

  # NOTE: Pre-feature invoices have no jsonb snapshot,
  # so a net term is derived from their own integer alias
  def snapshotted_payment_term
    if payment_term.present?
      PaymentTerm.from_h(payment_term)
    else
      PaymentTerm.from_net_payment_term(net_payment_term)
    end
  end

  def payment_term_label
    snapshotted_payment_term.label(issuing_date:)
  end

  def visible?
    !invisible?
  end

  def invisible?
    INVISIBLE_STATUS.key?(status.to_sym)
  end

  def web_url
    return if invisible?

    front_url = Rails.application.config.lago_front_url

    URI.join(front_url, "/#{organization.slug}/customer/#{customer_id}/", "invoice/#{id}/overview").to_s
  end

  def fee_total_amount_cents
    fees_amount_cents + taxes_amount_cents
  end

  def provider_taxes?
    applied_taxes.any?(&:provider_tax?)
  end

  def preload_contract_fee_taxes
    customer.taxes.load
    ActiveRecord::Associations::Preloader.new(
      records: fees.to_a,
      associations: [
        :applied_taxes, :contract_rate_card,
        {rate_card_rate: {rate_card: :taxes}, contract: [:taxes, {catalog_plan: :taxes}], billing_entity: :taxes}
      ]
    ).call
  end

  def booked_tax_by_fee
    # Native credit notes tax the credited amount at its rate and never read the per-row split.
    if provider_taxes?
      booked_tax = booked_tax_by_fee_tax
      fees.index_with { |fee| booked_tax_units(fee).sum { |unit| booked_tax.fetch(unit) } }
    else
      split_booked_tax(taxes_amount_cents, ordered_fees_for_booked_tax)
    end
  end

  # Native fee taxes round one by one while the invoice rounds once, and provider invoices booked
  # before fee amounts were stored drift the same way: split what the invoice charged, first
  # across its taxes, then within each tax across its fee rows, so a full credit matches both.
  def booked_tax_by_fee_tax
    ActiveRecord::Associations::Preloader.new(records: fees.select(&:persisted?), associations: :applied_taxes).call

    units = ordered_fees_for_booked_tax.flat_map { |fee| booked_tax_units(fee) }
    units_by_tax = booked_tax_units_by_invoice_tax(units)
    tax_amounts = booked_tax_by_invoice_tax(units_by_tax)

    booked = units_by_tax.values.zip(tax_amounts).each_with_object({}) do |(tax_units, amount_cents), split|
      split.merge!(split_booked_tax(amount_cents, tax_units))
    end
    units.index_with { |unit| booked.fetch(unit) }
  end

  # NOTE: a fee tax resolves to the invoice tax with the same code and rate. When no invoice tax
  #       has that rate (the fee and the invoice were taxed at different rates, e.g. the tax rate
  #       changed in between), it falls back to the invoice tax carrying the same code, but only
  #       if exactly one does: several invoice taxes sharing a code is the provider multi-rate
  #       case, where the rate is the only thing telling them apart.
  def applied_tax_for(fee_applied_tax)
    invoice_taxes = applied_taxes.to_a
    exact_match = invoice_taxes.find do |tax|
      tax.tax_code == fee_applied_tax.tax_code && tax.tax_rate == fee_applied_tax.tax_rate
    end
    return exact_match if exact_match

    code_matches = invoice_taxes.select { |tax| tax.tax_code == fee_applied_tax.tax_code }
    code_matches.first if code_matches.one?
  end

  def charge_amount_cents
    fees.charge.sum(:amount_cents)
  end

  def subscription_amount_cents
    fees.subscription.sum(:amount_cents)
  end

  def invoice_subscription(subscription_id)
    invoice_subscriptions.find_by(subscription_id:)
  end

  def sorted_invoice_subscriptions
    invoice_subscriptions.order_by_subscription_invoice_name
  end

  def sorted_subscriptions
    sorted_invoice_subscriptions.map(&:subscription)
  end

  def progressive_billing_last_applied_usage_threshold
    return unless progressive_billing?

    applied_usage_thresholds.order(created_at: :asc).last
  end

  def subscription_fees(subscription_id)
    invoice_subscription(subscription_id).fees
  end

  def progressive_billing_credits_for_subscription(subscription)
    credits.where(
      progressive_billing_invoice_id: subscription.invoices.progressive_billing.select(:id)
    )
  end

  def recurring_fees(subscription_id)
    subscription_fees(subscription_id)
      .joins(charge: :billable_metric)
      .where(billable_metric: {recurring: true})
      .where(billable_metric: {aggregation_type: %i[sum_agg unique_count_agg]})
      .where(charge: {pay_in_advance: false})
  end

  def recurring_breakdown(fee)
    service = case fee.charge.billable_metric.aggregation_type.to_sym
    when :sum_agg
      BillableMetrics::Breakdown::SumService
    when :unique_count_agg
      BillableMetrics::Breakdown::UniqueCountService
    else
      raise(NotImplementedError)
    end

    filters = {charge_id: fee.charge_id}
    if fee.charge_filter
      matching_result = Events::BillingPeriodFilters::MatchingAndIgnoredService.call(
        target_filter: Events::BillingPeriodFilters::FilterTarget.from_charge(charge: fee.charge, filter: fee.charge_filter)
      )
      filters[:charge_filter] = fee.charge_filter if fee.charge_filter
      filters[:matching_filters] = matching_result.matching_filters
      filters[:ignored_filters] = matching_result.ignored_filters
    end

    boundaries = {
      from_datetime: Time.zone.parse(fee.properties["charges_from_datetime"]),
      to_datetime: Time.zone.parse(fee.properties["charges_to_datetime"]),
      charges_duration: fee.properties["charges_duration"]
    }

    billing_context = Billing::Context.from(subscription: fee.subscription)
    provider = Events::Stores::Provider.new(organization:, billing_context:)

    metered_item = Fees::ChargeService::MeteredItem.from_charge(
      charge: fee.charge,
      boundaries: BillingPeriodBoundaries.from_fee(fee),
      charge_filter: fee.charge_filter
    )

    service.new(
      event_store: provider.store_for(metered_item:, boundaries:, filters:),
      metered_item:,
      billing_context:,
      boundaries:,
      filters:
    ).breakdown.breakdown
  end

  def charge_pay_in_advance_proration_range(fee, timestamp)
    date_service = Subscriptions::DatesService.new_instance(
      fee.subscription,
      Time.zone.at(timestamp),
      current_usage: true
    )

    event = Event.find_by(id: fee.pay_in_advance_event_id)

    return {} unless event

    number_of_days = Utils::Datetime.date_diff_with_timezone(
      event.timestamp,
      date_service.charges_to_datetime,
      customer.applicable_timezone
    )

    {
      number_of_days:,
      period_duration: date_service.charges_duration_in_days
    }
  end

  def total_due_amount_cents
    return 0 if voided?
    total_amount_cents - total_paid_amount_cents - offset_amount_cents
  end

  def total_settled_amount_cents
    total_paid_amount_cents + offset_amount_cents
  end

  # amount cents onto which we can issue a credit note
  def available_to_credit_amount_cents
    if version_number < CREDIT_NOTES_MIN_VERSION || draft? || credit_purchase?
      0
    elsif prepaid_credit_before_tax_amount_cents.positive?
      # Wallet credits round each fee cumulatively. Prorating the remaining fees again loses cents.
      remaining_invoice_amount_cents
    else
      [fees_available_to_credit_amount_cents, remaining_invoice_amount_cents].min
    end
  end

  # amount cents onto which we can issue a credit note as credit
  def creditable_amount_cents
    return 0 if credit?
    available_to_credit_amount_cents
  end

  # amount cents onto which we can issue a credit note as offset
  # when invoice type is credit theres no partial payments/refund/offset only full amount
  def offsettable_amount_cents
    due_amount_cents = total_due_amount_cents

    return total_amount_cents if credit? &&
      due_amount_cents.positive? &&
      (payment_pending? || payment_failed?)

    [due_amount_cents, creditable_amount_cents].min
  end

  # amount cents onto which we can issue a credit note as refund
  def refundable_amount_cents
    return 0 if version_number < CREDIT_NOTES_MIN_VERSION || draft?
    return 0 if !payment_succeeded? && total_paid_amount_cents == total_amount_cents

    remaining_paid_cents = total_paid_amount_cents - refunded_amount_cents

    # when invoice is for pre paid credits we can issue a credit note only as refund
    # so creditable_amount_cents is always 0 but on that case we should allow to issue a credit note
    # as refund only if the wallet balance is greater or equal than the remaining paid amount
    if credit?
      return [prepaid_credit_fee.creditable_from_wallet_amount_cents, remaining_paid_cents].min
    end

    refundable_cents = [remaining_paid_cents, creditable_amount_cents].min
    refundable_cents.negative? ? 0 : refundable_cents
  end

  # An invoice settled through a payment request has its payment attached to the request, not to the invoice
  def refundable_payment
    payments.succeeded.order(created_at: :desc).first ||
      Payment.succeeded
        .where(payable: payment_requests.payment_succeeded)
        .order(created_at: :desc)
        .first
  end

  # At most one: a partial unique index covers the open provider payments of an invoice
  def open_provider_payment
    payments.payment_type_provider.find_by(payable_payment_status: %w[pending processing])
  end

  # Credit invoices have a single credit-type fee linked to the wallet transaction
  def prepaid_credit_fee
    fees.first
  end

  def associated_active_wallet
    return if !credit? || customer.wallets.active.empty?

    prepaid_credit_invoice_wallet if prepaid_credit_invoice_wallet&.active?
  end

  def payment_dispute_losable?
    finalized? || voided?
  end

  def product_catalog?
    return true if contract? || credit_purchase?
    return contract_fees.any? if contract_fees.loaded?
    return fees.any? { it.contract_id.present? } if fees.loaded?

    contract_fees.exists?
  end

  def recurring?
    if contract?
      self.class.recurring_contract?(billing_operations, at: created_at, timezone:)
    else
      invoice_subscriptions.first&.recurring? || false
    end
  end

  def issuing_date_billing_entity
    (contract? && billing_entity) || customer.billing_entity
  end

  def contract_processing_date
    # All operations in a batch share one timestamp. Older links can lack it.
    processed_at = billing_operations.find(&:processed_at)&.processed_at
    (processed_at || created_at).in_time_zone(timezone).to_date
  end

  def issuing_date_on_finalization
    today = Time.current.in_time_zone(customer.applicable_timezone).to_date
    # Immediate billing already applied the period-end adjustment unless finalization was delayed.
    return issuing_date if contract? && generating? && today <= expected_finalization_date

    adjustment = customer.applicable_subscription_invoice_issuing_date_adjustment(billing_entity: issuing_date_billing_entity)
    return today unless adjustment == "keep_anchor" && recurring?
    return issuing_date unless contract?

    # A billing entity settings job may not have updated the draft yet.
    settings = Invoices::IssuingDateService.new(
      customer_settings: customer, billing_entity_settings: issuing_date_billing_entity, recurring: true
    )
    contract_processing_date + settings.issuing_date_adjustment
  end

  # Assigns without saving: the caller saves the invoice with its other changes.
  def assign_finalization_dates
    self.issuing_date = issuing_date_on_finalization
    self.payment_due_date = snapshotted_payment_term.due_date_for(issuing_date)
  end

  # An advance_charges invoice rebuilt from a voided one: no coupon or wallet applies to it.
  def regenerated_advance_charges?
    advance_charges? && voided_invoice_id.present?
  end

  # An original advance_charges invoice, paid when issued.
  def paid_advance_charges?
    advance_charges? && !regenerated_advance_charges?
  end

  def subscription_gated?
    open? && subscriptions.any?(&:gated?)
  end

  # Kept open until it is paid: a gated subscription invoice or a credit purchase. A purchase that finalizes
  # before its payment stays open only until Invoices::FinalizeCreditPurchaseJob runs.
  def gated?
    (open? && credit_purchase?) || subscription_gated?
  end

  # One-offs and credit purchases are paid in full, so no credit note or wallet credit reduces them.
  def applies_customer_credits?
    !one_off? && !credit_purchase?
  end

  def subscription_payment_gated?
    open? && subscriptions.any?(&:payment_gated?)
  end

  def credit_purchase_awaiting_taxes?
    credit_purchase? && open? && tax_pending?
  end

  # Statuses of an invoice whose taxes are not known yet. Assigned only: the calling service saves.
  def assign_pending_tax_statuses(finalizing:)
    self.status = (subscription_gated? ? :open : :pending) if finalizing
    self.tax_status = :pending
  end

  # The finalization step creates a purchase's receipt once the real number exists.
  def receipt_awaits_finalization?
    credit_purchase? && !finalized?
  end

  def credit_purchase_finalizes_before_payment?
    credit_purchase? && purchased_catalog_wallet_transaction&.finalizes_before_payment? == true
  end

  def voidable?
    if payment_dispute_lost_at? || total_paid_amount_cents > 0 || has_non_voided_credit_notes?
      return false
    end

    finalized? && (payment_pending? || payment_failed?)
  end

  # Checks if all charges from subscription plans have corresponding fees
  # For charges without filters: requires a base fee (charge_filter_id IS NULL)
  # For charges with filters: requires BOTH a base fee AND fees for each filter
  def all_charges_have_fees?
    return true unless subscription?

    all_charges_have_base_fees? && all_charge_filters_have_fees?
  end

  def all_fixed_charges_have_fees?
    return true unless subscription?

    matching_fees = fees.fixed_charge
      .where("fees.fixed_charge_id = fixed_charges.id AND fees.subscription_id = subscriptions.id")

    FixedCharge.joins(plan: :subscriptions)
      .where(subscriptions: {id: subscriptions.select(:id)})
      .where.not(matching_fees.select(1).arel.exists)
      .none?
  end

  def has_different_boundaries_for_subscription_and_charges?(subscription)
    invoice_subscription = invoice_subscription(subscription.id)
    subscription_from = invoice_subscription.from_datetime_in_customer_timezone&.to_date
    subscription_to = invoice_subscription.to_datetime_in_customer_timezone&.to_date
    charges_from = invoice_subscription.charges_from_datetime_in_customer_timezone&.to_date
    charges_to = invoice_subscription.charges_to_datetime_in_customer_timezone&.to_date

    subscription_from != charges_from && subscription_to != charges_to
  end

  def has_different_boundaries_for_subscription_and_fixed_charges?(subscription)
    invoice_subscription = invoice_subscription(subscription.id)
    subscription_from = invoice_subscription.from_datetime_in_customer_timezone&.to_date
    subscription_to = invoice_subscription.to_datetime_in_customer_timezone&.to_date
    fixed_charges_from = invoice_subscription.fixed_charges_from_datetime_in_customer_timezone&.to_date
    fixed_charges_to = invoice_subscription.fixed_charges_to_datetime_in_customer_timezone&.to_date

    subscription_from != fixed_charges_from && subscription_to != fixed_charges_to
  end

  def mark_as_dispute_lost!(timestamp = Time.current)
    self.payment_dispute_lost_at ||= timestamp
    self.payment_overdue = false
    save!
  end

  def should_sync_invoice?
    !self_billed && finalized? && syncs_to_accounting?(:sync_invoices) && !product_catalog?
  end

  def accounting_integration_customer
    if organization.feature_flag_enabled?(:multi_connection)
      accounting_connection&.integration_customer
    else
      customer.legacy_accounting_customer
    end
  end

  def accounting_integration
    accounting_integration_customer&.integration
  end

  def syncs_to_accounting?(setting)
    accounting_integration&.public_send(setting) == true
  end

  def should_sync_hubspot_invoice?
    finalized? && should_update_hubspot_invoice?
  end

  def should_sync_salesforce_invoice?
    !self_billed && finalized? && salesforce_integration_customer.present?
  end

  def should_update_hubspot_invoice?
    !self_billed && hubspot_integration_customer&.integration&.sync_invoices == true
  end

  def hubspot_integration_customer
    crm_integration_customer(IntegrationCustomers::HubspotCustomer)
  end

  def salesforce_integration_customer
    crm_integration_customer(IntegrationCustomers::SalesforceCustomer)
  end

  def should_deliver_finalized_email?
    License.premium? && billing_entity.email_settings.include?("invoice.finalized")
  end

  def document_invoice_name
    return I18n.t("invoice.self_billed.document_name") if self_billed?

    tax_invoice_country = TAX_INVOICE_LABEL_COUNTRIES.include?(billing_entity.country)
    if credit? || (credit_purchase? && !(tax_invoice_country && taxes_amount_cents.positive?))
      return I18n.t("invoice.prepaid_credit_invoice")
    end

    if tax_invoice_country
      return I18n.t("invoice.paid_tax_invoice") if paid_advance_charges?
      return I18n.t("invoice.document_tax_name")
    end

    return I18n.t("invoice.paid_invoice") if paid_advance_charges?

    I18n.t("invoice.document_name")
  end

  def tax_integration_customer
    if organization.feature_flag_enabled?(:multi_connection)
      tax_connection&.integration_customer
    else
      customer.legacy_tax_customer
    end
  end

  def should_apply_provider_tax?
    should_finalize_invoice = Invoices::TransitionToFinalStatusService.new(invoice: self).should_finalize_invoice?

    fees.any? && should_finalize_invoice
  end

  def allow_manual_payment?
    MANUALLY_PAYABLE_INVOICE_STATUS.include?(status.to_sym)
  end

  def payment_provider_customer
    if !organization.feature_flag_enabled?(:multi_connection)
      customer.legacy_payment_provider_customer
    elsif payment_connection
      payment_connection.payment_provider_customer
    else
      customer.payment_connection
    end
  end

  def payment_provider
    if organization.feature_flag_enabled?(:multi_connection)
      payment_provider_customer&.payment_provider
    else
      customer.legacy_payment_provider
    end
  end

  def payment_provider_type
    if organization.feature_flag_enabled?(:multi_connection)
      payment_provider&.payment_type
    else
      customer.payment_provider
    end
  end

  def payment_provider_code
    if organization.feature_flag_enabled?(:multi_connection)
      payment_provider&.code
    else
      customer.payment_provider_code
    end
  end

  def x402_payment_eligible?
    x402_payment_refusal.nil?
  end

  def x402_payment_refusal
    if !finalized? || payment_succeeded? || !total_due_amount_cents.positive?
      "invalid_invoice_status_or_payment_status"
    elsif currency != X402::Settlements::SettleService::INVOICE_CURRENCY
      "invoice_currency_not_supported"
    elsif !customer.wallets.active.exists?(x402_enabled: true)
      "wallet_not_x402_enabled"
    elsif x402_payment_in_progress?
      "invoice_payment_pending"
    end
  end

  def x402_payment_url
    File.join(ENV["LAGO_API_URL"], "api/v1/x402/invoice_payments", x402_payment_token) if x402_payment_token.present?
  end

  # A safeguard while we're populating the expected finalization date.
  # We can drop it once fill_expected_finalization_date has been run.
  def expected_finalization_date
    read_attribute(:expected_finalization_date) || issuing_date
  end

  private

  def crm_integration_customer(type)
    if organization.feature_flag_enabled?(:multi_connection)
      integration_customer = crm_connection&.integration_customer
      integration_customer if integration_customer.is_a?(type)
    else
      customer.legacy_crm_customer(type)
    end
  end

  def document_url_anchor_date
    payment_due_date || issuing_date
  end

  def fees_available_to_credit_amount_cents
    booked_tax = booked_tax_by_fee

    fees.sum { |fee| creditable_share(fee) * (fee.sub_total_excluding_taxes_amount_cents + booked_tax.fetch(fee)) }.round
  end

  def ordered_fees_for_booked_tax
    fees.sort_by.with_index { |fee, index| [fee.created_at || Time.zone.at(0), fee.id.to_s, index] }
  end

  def booked_tax_units(fee)
    rows = fee.applied_taxes.sort_by { |row| row.id.to_s }
    rows.empty? ? [fee] : rows
  end

  # Fees without rows and rows matching no invoice tax share one group, weighted by their own
  # cents, so the invoice tax is still spent in full.
  def booked_tax_units_by_invoice_tax(units)
    units
      .group_by { |unit| applied_tax_for(unit) if unit.is_a?(Fee::AppliedTax) }
      .sort_by.with_index { |(tax, _), index| tax ? [0, tax.tax_code, tax.tax_rate, index] : [1, index] }
      .to_h
  end

  def booked_tax_by_invoice_tax(units_by_tax)
    booked = units_by_tax.map do |tax, tax_units|
      tax ? tax.amount_cents : tax_units.sum { |unit| booked_tax_cents(unit) }
    end
    exact = units_by_tax.values.map { |tax_units| tax_units.sum { |unit| exact_tax_cents(unit) } }

    if booked.sum == taxes_amount_cents
      booked
    else
      Integrations::Aggregator::Taxes::Allocation.call(taxes_amount_cents, booked_tax_weights(exact, booked))
    end
  end

  def split_booked_tax(amount_cents, units)
    booked = units.map { |unit| booked_tax_cents(unit) }
    exact = units.map { |unit| exact_tax_cents(unit) }
    split = if booked.sum == amount_cents
      booked
    else
      Integrations::Aggregator::Taxes::Allocation.call(amount_cents, booked_tax_weights(exact, booked))
    end

    units.zip(split).to_h
  end

  # Taxes billed before exact amounts were stored carry none, so their rounded cents weight the
  # split; when those are zero too, the cents still land on the first rows.
  def booked_tax_weights(exact, booked)
    if exact.sum.nonzero?
      exact
    elsif booked.sum.nonzero?
      booked
    else
      Array.new(exact.size, 1)
    end
  end

  def booked_tax_cents(unit)
    unit.is_a?(Fee) ? unit.taxes_amount_cents : unit.amount_cents
  end

  def exact_tax_cents(unit)
    unit.is_a?(Fee) ? unit.taxes_precise_amount_cents : unit.precise_amount_cents
  end

  def remaining_invoice_amount_cents
    [sub_total_including_taxes_amount_cents - credit_notes.sum(:total_amount_cents), 0].max
  end

  def creditable_share(fee)
    fee.amount_cents.zero? ? 0 : fee.creditable_amount_cents.fdiv(fee.amount_cents)
  end

  # Returns the wallet associated with this credit invoice's prepaid credit fee.
  # Can be nil for historical invoices where the fee or wallet transaction is missing.
  def prepaid_credit_invoice_wallet
    return unless credit?

    prepaid_credit_fee.prepaid_credit_fee_wallet
  end

  # Checks that every charge has at least one fee without a filter (charge_filter_id IS NULL)
  # This "base fee" is created for charges without filters, or for unmatched events when filters exist
  def all_charges_have_base_fees?
    !Charge.exists?(
      Charge.joins(plan: :subscriptions)
        .where(subscriptions: {id: subscriptions.select(:id)})
        .where.not(
          id: fees.charge.where(charge_filter_id: nil).select(:charge_id)
        )
    )
  end

  # Checks that every charge filter has a corresponding fee
  # Only relevant for charges that have filters defined
  def all_charge_filters_have_fees?
    !ChargeFilter.exists?(
      ChargeFilter.joins(charge: {plan: :subscriptions})
        .where(subscriptions: {id: subscriptions.select(:id)})
        .where.not(
          id: fees.charge.where.not(charge_filter_id: nil).select(:charge_filter_id)
        )
    )
  end

  def should_assign_sequential_id?
    status_changed_to_finalized?
  end

  def handle_void_transition!
    update!(
      ready_for_payment_processing: false,
      payment_overdue: false,
      voided_at: Time.current
    )
  end

  def ensure_number
    self.number = "#{billing_entity.document_number_prefix}-DRAFT" if number.blank? && !status_changed_to_finalized?

    return unless status_changed_to_finalized?

    if billing_entity.per_customer? || self_billed
      # NOTE: Example of expected customer slug format is ORG_PREFIX-005
      customer_slug = "#{billing_entity.document_number_prefix}-#{format("%03d", customer.sequential_id)}"
      formatted_sequential_id = format("%03d", sequential_id)

      self.number = "#{customer_slug}-#{formatted_sequential_id}"
    else
      billing_entity_formatted_sequential_id = format("%03d", billing_entity_sequential_id)
      formatted_year_and_month = Time.now.in_time_zone(billing_entity.timezone || "UTC").strftime("%Y%m")

      self.number = "#{billing_entity.document_number_prefix}-#{formatted_year_and_month}-#{billing_entity_formatted_sequential_id}"
    end
  end

  def ensure_billing_entity_sequential_id
    return if self_billed?
    return if billing_entity_sequential_id

    # NOTE: this should actually be run by the state machine, however,
    #       we are not using it and status is changed without calling the state machine event
    return unless status_changed_to_finalized?

    self.billing_entity_sequential_id = generate_billing_entity_sequential_id
  end

  def generate_billing_entity_sequential_id
    # Use advisory lock to ensure only one process can generate IDs for this billing entity at a time
    lock_key = "billing_entity_sequential_id_#{billing_entity_id}"

    result = Invoice.with_advisory_lock(lock_key, transaction: true, timeout_seconds: 10.seconds) do
      billing_entity_sequential_id = billing_entity
        .invoices
        .non_self_billed
        .with_generated_number
        .maximum(:billing_entity_sequential_id) || 0

      loop do
        billing_entity_sequential_id += 1
        break billing_entity_sequential_id unless billing_entity.invoices.non_self_billed.with_generated_number.exists?(billing_entity_sequential_id:)
      end
    end

    # NOTE: If the application was unable to acquire the lock, the block returns false
    raise(SequenceError, "Unable to acquire lock on the database") unless result

    result
  end

  def ensure_organization_sequential_id
    return if organization_sequential_id.present? && organization_sequential_id.positive?
    return unless status_changed_to_finalized?

    self.organization_sequential_id = generate_organization_sequential_id
    self.billing_entity_sequential_id = organization_sequential_id
  end

  def generate_organization_sequential_id
    timezone = organization.timezone || "UTC"
    organization_sequence_scope = organization.invoices.with_generated_number.where(
      "date_trunc('month', created_at::timestamptz AT TIME ZONE ?)::date = ?",
      timezone,
      Time.now.in_time_zone(timezone).beginning_of_month.to_date
    ).non_self_billed

    result = Invoice.with_advisory_lock(
      organization_id,
      transaction: true,
      timeout_seconds: 10.seconds
    ) do
      organization_sequential_id = organization
        .invoices
        .non_self_billed
        .maximum(:organization_sequential_id) || 0

      # NOTE: Start with the most recent sequential id and find first available sequential id that haven't occurred
      loop do
        organization_sequential_id += 1

        break organization_sequential_id unless organization_sequence_scope.exists?(organization_sequential_id:)
      end
    end

    # NOTE: If the application was unable to acquire the lock, the block returns false
    raise(SequenceError, "Unable to acquire lock on the database") unless result

    result
  end

  def status_changed_to_finalized?
    status_changed?(from: "draft", to: "finalized") ||
      status_changed?(from: "generating", to: "finalized") ||
      status_changed?(from: "open", to: "finalized") ||
      (credit_purchase? && status_changed?(from: "closed", to: "finalized")) ||
      status_changed?(from: "failed", to: "finalized") ||
      status_changed?(from: "pending", to: "finalized")
  end

  def set_finalized_at
    return unless status_changed_to_finalized?

    self.finalized_at ||= Time.current
  end

  def validate_x402_connection_organization
    connection = X402::Connection.with_discarded.find_by(id: x402_connection_id)

    if connection && connection.organization_id != organization_id
      errors.add(:x402_connection, :must_belong_to_same_organization)
    end
  end

  def x402_payment_in_progress?
    x402_settlements.where(payment_id: nil).where.not(status: :failed).exists? ||
      (credit? && wallet_transactions.x402.exists?)
  end
end

# == Schema Information
#
# Table name: invoices
# Database name: primary
#
#  id                                      :uuid             not null, primary key
#  applied_grace_period                    :integer
#  coupons_amount_cents                    :bigint           default(0), not null
#  credit_notes_amount_cents               :bigint           default(0), not null
#  credit_purchase_payment_refused         :boolean          default(FALSE), not null
#  currency                                :string
#  expected_finalization_date              :date
#  fees_amount_cents                       :bigint           default(0), not null
#  file                                    :string
#  finalized_at                            :datetime
#  invoice_type                            :integer          default("subscription"), not null
#  issuing_date                            :date
#  net_payment_term                        :integer          default(0)
#  number                                  :string           default(""), not null
#  payment_attempts                        :integer          default(0), not null
#  payment_dispute_lost_at                 :datetime
#  payment_due_date                        :date
#  payment_overdue                         :boolean          default(FALSE)
#  payment_status                          :integer          default("pending"), not null
#  payment_term                            :jsonb
#  payment_term_source                     :string
#  prepaid_credit_after_tax_amount_cents   :bigint           default(0), not null
#  prepaid_credit_amount_cents             :bigint           default(0), not null
#  prepaid_credit_before_tax_amount_cents  :bigint           default(0), not null
#  prepaid_granted_credit_amount_cents     :bigint
#  prepaid_purchased_credit_amount_cents   :bigint
#  progressive_billing_credit_amount_cents :bigint           default(0), not null
#  progressive_billing_trigger             :enum
#  purchase_order_number                   :string
#  ready_for_payment_processing            :boolean          default(TRUE), not null
#  ready_to_be_refreshed                   :boolean          default(FALSE), not null
#  search_terms                            :text
#  self_billed                             :boolean          default(FALSE), not null
#  skip_automatic_payment                  :boolean
#  skip_charges                            :boolean          default(FALSE), not null
#  status                                  :integer          default("finalized"), not null
#  sub_total_excluding_taxes_amount_cents  :bigint           default(0), not null
#  sub_total_including_taxes_amount_cents  :bigint           default(0), not null
#  tax_status                              :enum
#  taxes_amount_cents                      :bigint           default(0), not null
#  taxes_rate                              :float            default(0.0), not null
#  timezone                                :string           default("UTC"), not null
#  total_amount_cents                      :bigint           default(0), not null
#  total_paid_amount_cents                 :bigint           default(0), not null
#  version_number                          :integer          default(4), not null
#  voided_at                               :datetime
#  x402_payment_token                      :string
#  xml_file                                :string
#  created_at                              :datetime         not null
#  updated_at                              :datetime         not null
#  billing_entity_id                       :uuid             not null
#  billing_entity_sequential_id            :integer
#  customer_id                             :uuid
#  organization_id                         :uuid             not null
#  organization_sequential_id              :integer          default(0), not null
#  payment_method_id                       :uuid
#  sequential_id                           :integer
#  voided_invoice_id                       :uuid
#  x402_connection_id                      :uuid
#
# Indexes
#
#  idx_invoices_organization_id_status                             (organization_id,status)
#  idx_on_billing_entity_id_billing_entity_sequential__bd26b2e655  (billing_entity_id,billing_entity_sequential_id DESC)
#  idx_on_organization_id_organization_sequential_id_2387146f54    (organization_id,organization_sequential_id DESC)
#  index_invoices_by_cursor                                        (organization_id,issuing_date DESC,created_at DESC,id)
#  index_invoices_on_customer_billing_entity_sequential            (customer_id,billing_entity_id,sequential_id) UNIQUE
#  index_invoices_on_number                                        (number)
#  index_invoices_on_organization_id_and_created_at                (organization_id,created_at)
#  index_invoices_on_organization_id_and_customer_id               (customer_id,organization_id)
#  index_invoices_on_organization_id_invoice_type_cursor           (organization_id,invoice_type,issuing_date DESC,created_at DESC,id)
#  index_invoices_on_organization_id_lower_purchase_order_number   (organization_id, lower((purchase_order_number)::text))
#  index_invoices_on_organization_id_number_gin_trgm_ops           (organization_id,number) USING gin
#  index_invoices_on_organization_id_overdue_cursor                (organization_id,issuing_date DESC,created_at DESC,id) WHERE (payment_overdue = true)
#  index_invoices_on_organization_id_search_terms_gin_trgm_ops     (organization_id,search_terms) USING gin
#  index_invoices_on_payment_due_date                              (payment_due_date) WHERE ((status = 1) AND (payment_status <> 1) AND (payment_overdue = false) AND (payment_dispute_lost_at IS NULL))
#  index_invoices_on_payment_method_id                             (payment_method_id)
#  index_invoices_on_ready_to_be_refreshed                         (ready_to_be_refreshed) WHERE (ready_to_be_refreshed = true)
#  index_invoices_on_voided_invoice_id                             (voided_invoice_id)
#  index_invoices_on_x402_connection_id                            (x402_connection_id) WHERE (x402_connection_id IS NOT NULL)
#  index_invoices_on_x402_payment_token                            (x402_payment_token) UNIQUE WHERE (x402_payment_token IS NOT NULL)
#
# Foreign Keys
#
#  fk_rails_...  (billing_entity_id => billing_entities.id)
#  fk_rails_...  (customer_id => customers.id)
#  fk_rails_...  (organization_id => organizations.id)
#  fk_rails_...  (payment_method_id => payment_methods.id)
#  fk_rails_...  (x402_connection_id => x402_connections.id)
#
