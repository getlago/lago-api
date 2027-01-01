# frozen_string_literal: true

# The product-catalog runtime object: what a customer signed. It can price
# through a plan, through directly attached rate cards, or both — the
# plan-less shape is native (plan_id is nullable). Legacy billing keeps its
# own `subscriptions` table; the two engines never share rows.
class Contract < ApplicationRecord
  include BillingPausable
  include BillingPeriodDateDiff
  include ConnectionResolvable
  include Currencies
  include HasPurchaseOrderNumber
  include PaperTrailTraceable
  include Terminatable

  STATUSES = {
    draft: "draft",
    pending: "pending",
    active: "active",
    terminated: "terminated",
    canceled: "canceled"
  }.freeze

  PAYMENT_METHOD_TYPES = {provider: "provider", manual: "manual"}.freeze

  # A draft is live (it holds its external id, stays editable and can be
  # canceled) but never billable.
  LIVE_STATUSES = %w[draft pending active].freeze

  # Live contracts accepting rate changes and usage billing. Terminated cards with owed
  # coverage remain discoverable separately through their billing cursors.
  BILLABLE_STATUSES = %w[active].freeze

  # A terminated contract's wallets still owe its last usage and drafts until they are billed.
  WALLET_REFRESH_STATUSES = %w[active terminated].freeze

  self.ignored_columns += %w[billing_time]

  enum :status, STATUSES, validate: true
  enum :payment_method_type, PAYMENT_METHOD_TYPES, validate: true, prefix: true

  belongs_to :organization
  # with_discarded: a terminated contract must still resolve its customer and
  # catalog plan after they are discarded — history, serializers and invoices
  # read through these associations.
  belongs_to :customer, -> { with_discarded }
  belongs_to :catalog_plan, -> { with_discarded }, optional: true
  belongs_to :billing_entity, optional: true
  belongs_to :payment_method, optional: true

  has_many :applied_rate_cards, class_name: "ContractRateCard"
  has_many :billing_object_connections, as: :owner, dependent: :destroy
  has_many :wallets, class_name: "CatalogWallet"
  has_many :daily_usages
  has_many :fees
  has_many :entitlements, class_name: "Entitlement::Entitlement"
  has_many :entitlement_removals, class_name: "Entitlement::SubscriptionFeatureRemoval"
  has_many :invoices, -> { distinct }, through: :fees
  has_many :applied_invoice_custom_sections,
    class_name: "Contract::AppliedInvoiceCustomSection",
    dependent: :destroy
  has_many :selected_invoice_custom_sections,
    through: :applied_invoice_custom_sections,
    source: :invoice_custom_section
  has_many :applied_taxes, class_name: "Contract::AppliedTax", dependent: :destroy
  has_many :taxes, through: :applied_taxes
  has_many :contract_alerts,
    ->(contract) { where(organization_id: contract.organization_id) },
    class_name: "UsageMonitoring::ContractAlert",
    foreign_key: :contract_external_id,
    primary_key: :external_id
  has_one :contract_activity, class_name: "UsageMonitoring::ContractActivity"

  # The live contracts for an external id: at most one per status (the partial
  # unique index is per status), so a pending replacement can coexist with the
  # active contract. Terminated and canceled siblings are history.
  scope :live, -> { where(status: LIVE_STATUSES) }

  # Terminated contracts can still owe coverage until their final operation is processed.
  scope :eligible_for_billing, ->(timestamp) { where(status: %w[active terminated], started_at: ..timestamp) }

  # A canceled contract never took effect and has no fees, so it no longer freezes the
  # plan, rate cards or product filters it was built from. A draft still does.
  scope :not_canceled, -> { where.not(status: :canceled) }

  # The contracts that follow their plan, as #sync_from_plan? reads it, and the others.
  scope :synced_from_plan, -> { where.not(catalog_plan_id: nil).where(sync_from_plan: [true, nil]) }
  scope :not_synced_from_plan, -> { where(catalog_plan_id: nil).or(where(sync_from_plan: false)) }

  # Pending activation candidates whose start has arrived. A date starts at the
  # customer's local midnight. No timezone expression, so the bound stays on
  # index_contracts_on_started_at_pending. Leaves out what #awaiting_first_rate_card? holds back.
  scope :due_for_activation, ->(timestamp) {
    pending.where(started_at: ..timestamp).where(arel_table[:catalog_plan_id].not_eq(nil).or(rate_cards_exist))
  }

  # Active contracts whose planned end has arrived, compared as an instant like the start, and the
  # pending ones still waiting for their first rate card (#awaiting_first_rate_card?), which never start.
  scope :due_for_termination, ->(timestamp) {
    where(ended_at: ..timestamp).merge(active.or(pending.where(catalog_plan_id: nil).where(rate_cards_exist.not)))
  }

  scope :awaiting_wallet_refresh, -> { where(awaiting_wallet_refresh: true) }

  scope :due_for_wallet_refresh, -> {
    awaiting_wallet_refresh.where(status: WALLET_REFRESH_STATUSES).joins(:customer).merge(Customer.without_tax_errors)
  }

  validates :external_id, presence: true
  validates :code, presence: true, on: :create
  validates :code, uniqueness: {scope: [:organization_id, :external_id]}, allow_nil: true, if: :will_save_change_to_code?
  validates :currency, inclusion: {in: currency_list}, if: :will_save_change_to_currency?

  validate :validate_started_before_ended
  validate :validate_code_unchanged, on: :update

  # Termination ends the agreement in force, so it prefers the active contract,
  # then a pending replacement, then a draft. started_at/created_at break ties
  # deterministically within a status.
  def self.terminatable_by_external_id(external_id)
    live.where(external_id:)
      .order(Arel.sql("status = 'active' DESC, status = 'pending' DESC"), started_at: :desc, created_at: :desc)
      .first
  end

  # Correlated condition for the scopes: the contract has a rate card.
  def self.rate_cards_exist
    ContractRateCard.where(ContractRateCard.arel_table[:contract_id].eq(arel_table[:id])).arel.exists
  end

  # A signed anchor applies in every timezone. Without one, the contract
  # reports its customer-local start day, while a card supplies its own timezone.
  def effective_billing_anchor_date(timezone: nil)
    billing_anchor_date || started_at&.in_time_zone(timezone || customer.applicable_timezone)&.to_date
  end

  # Billing stops at the planned end or the termination, whichever comes first.
  def billing_ends_at
    [ended_at, terminated_at].compact.min
  end

  def billing_cycle_credit_allocations
    CatalogWalletCreditAllocation.billing_cycle
      .joins(:catalog_wallet).merge(CatalogWallet.kept)
      .where(organization_id:, catalog_wallets: {contract_id: id})
  end

  # The clock terminates an ended contract every few minutes: its end date counts before that.
  def open_for_wallet_credit?
    BILLABLE_STATUSES.include?(status) && (billing_ends_at.nil? || billing_ends_at > Time.current)
  end

  # Terminated, with every obligation processed and no invoice left whose fees can be computed again
  # (a generating one, or a draft that refreshes before it is finalized).
  def billing_finished?
    return false unless terminated?
    # The card's clock holds its next obligation until BillingOperations::ScheduleService persists it
    return false if applied_rate_cards.priced.starting_before_contract_end.where.not(next_billing_at: nil).exists?

    operations = BillingOperation.where(organization_id:, contract_rate_card_id: applied_rate_cards.select(:id))
    operations.pending.processable.none? &&
      operations.completed.joins(:invoice).where(invoices: {status: %i[generating draft]}).none?
  end

  # A period that ended on a card, of a replaced contract included, leaves the usage before the billing run writes its
  # fees, so a lifetime value would dip: the lifetime alerts that read the card wait until billing moves its clock.
  def alerts_awaiting_billing(alerts, timestamp)
    lifetime_alerts = alerts.select(&:window_lifetime?)
    return [] if lifetime_alerts.empty?

    due_rate_cards = ContractRateCard.due_for_billing(timestamp)
      .where(organization_id:, contracts: {customer_id:, external_id:}).includes(rate_card: :product).map(&:rate_card)
    lifetime_alerts.select { |alert| due_rate_cards.any? { alert.rate_card_in_scope?(it) } }
  end

  # Rate cards are edited while draft or pending only: once the agreement is
  # active (or ended) they are signed, and an active one only takes new cards.
  # Unit changes on an active contract are a lifecycle concern priced by the
  # billing engine, not an authoring edit.
  # The contract's own settings follow Contracts::UpdateService instead.
  def editable?
    draft? || pending?
  end

  def activation_due?(at:)
    pending? && started_at.present? && started_at <= at && customer.kept?
  end

  # A card added to an active contract starts today by default: without a plan, the contract waits for its
  # first card, which then bills from the contract's start. A plan-based contract without cards still starts:
  # its plan can carry only wallets or entitlements.
  def awaiting_first_rate_card?
    catalog_plan_id.nil? && applied_rate_cards.none?
  end

  # Whether the contract follows its plan. Null reads as following it: a contract without a plan stores
  # none, nor does one written by a version older than the column.
  def sync_from_plan?
    catalog_plan_id.present? && sync_from_plan != false
  end

  # The plan the contract follows. Billing reads it rather than catalog_plan, which is only the plan the
  # contract came from when it isn't synced.
  def synced_plan
    catalog_plan if sync_from_plan?
  end

  def synced_plan_id
    catalog_plan_id if sync_from_plan?
  end

  # The currency fees bill in, stored at creation so that a later change of the customer's leaves it.
  # Only a contract created by a version older than the column has none: it reads its plan's, else
  # its customer's, else the organization default.
  def currency
    super || catalog_plan&.currency || customer.currency || organization.default_currency
  end

  # The contract's title on invoices, credit notes and receipts. A plan-less contract
  # without a name falls back to its code, which every contract has.
  def invoice_name
    name.presence || catalog_plan&.invoice_display_name.presence || catalog_plan&.name.presence || code
  end

  # A refresh flag, not a change clients see: V2::ContractSerializer renders updated_at and the model is versioned.
  def update_awaiting_wallet_refresh!(value)
    update_columns(awaiting_wallet_refresh: value) # rubocop:disable Rails/SkipsModelValidations
  end

  def flag_wallets_for_refresh(only_when_unflagged: false)
    return false if only_when_unflagged && awaiting_wallet_refresh?
    return false unless wallets.not_terminated.exists?

    scope = Contract.where(id:)
    scope = scope.where(awaiting_wallet_refresh: false) if only_when_unflagged
    # A refresh flag the job clears with the real change, so updated_at and the PaperTrail history stay.
    changed = scope.update_all(awaiting_wallet_refresh: true) # rubocop:disable Rails/SkipsModelValidations, Lago/UpdateAllUpdatedAt
    changed.positive?
  end

  def applicable_billing_entity
    billing_entity || customer&.billing_entity
  end

  def applicable_billing_entity_id
    billing_entity_id || customer&.billing_entity_id
  end

  # Capture the timezone and derive lifecycle dates from that same snapshot on creation.
  def rate_card_creation_attributes(billing_anchor_date: nil)
    timezone = customer.applicable_timezone
    default_rate_card_lifecycle(billing_anchor_date:, timezone:).merge(billing_timezone: timezone)
  end

  # The billing lifecycle a rate card inherits: it starts on the contract's start
  # day in the card's timezone (the customer's when the card is created) and
  # shares its anchor and clock. An explicit anchor overrides the default.
  def default_rate_card_lifecycle(billing_anchor_date: nil, timezone: customer.applicable_timezone)
    start_day = started_at.in_time_zone(timezone).to_date
    {
      effective_date: start_day,
      billing_anchor_date: billing_anchor_date || effective_billing_anchor_date(timezone:),
      next_billing_at: started_at
    }
  end

  # The product filters a card of the contract prices during the window, each with the windows it
  # prices them in: [from, to) pairs clipped to the window, `to` nil when the card prices the filter
  # through the window's end. A product priced per filter has one billing segment per filter, all
  # asking for the same window.
  def priced_product_filters(product_id:, started_at:, ended_at:)
    @priced_product_filters ||= {}
    @priced_product_filters[[product_id, started_at, ended_at]] ||=
      clip_windows(product_filter_pricing_windows(product_id:), started_at:, ended_at:)
  end

  # The product filters of the cards added to the active contract with a start before their addition,
  # with the windows between the two, as [from, to, rank]. Another card pricing the usage then keeps
  # it, but a filter without a card doesn't take it. The lowest rank goes first: arrears cards, as
  # advance ones don't replay past events, then the first added, which may have billed the usage.
  def backdated_product_filters(product_id:, started_at:, ended_at:)
    @backdated_product_filters ||= {}
    @backdated_product_filters[[product_id, started_at, ended_at]] ||=
      clip_windows(product_filter_backdated_windows(product_id:), started_at:, ended_at:)
  end

  def product_filter_pricing_changes?(product_id:, started_at:, ended_at:)
    @product_filter_pricing_changes ||= {}
    @product_filter_pricing_changes.fetch([product_id, started_at, ended_at]) do |key|
      @product_filter_pricing_changes[key] = [
        priced_product_filters(product_id:, started_at:, ended_at:),
        backdated_product_filters(product_id:, started_at:, ended_at:)
      ].any? { |filters| filters.each_value.any? { |windows| windows.map { it.first(2) } != [[started_at, nil]] } }
    end
  end

  private

  # A filter is priced by the version of its card in effect (ContractRateCards::SelectEffectiveService):
  # the latest effective instant in each card's own calendar, with creation order breaking ties.
  # A version prices from that instant, or from its first rate when that starts later, until the
  # next version takes over, and not at all without a rate (Billing::RateCards::Schedule).
  # A card added to an active contract prices from its addition at the earliest: usage received
  # before it stays with the filter that was pricing it, which may have billed it already.
  def product_filter_pricing_windows(product_id:)
    @product_filter_pricing_windows ||= {}
    @product_filter_pricing_windows[product_id] ||= begin
      cards, first_rate_at = product_filter_cards(product_id:)

      cards
        .map { |filter_id, rate_card_id, starts_at, added_at, _| [filter_id, rate_card_id, [starts_at, added_at].compact.max] }
        .group_by(&:first)
        .transform_values { |versions| pricing_windows(versions, first_rate_at) }
        .reject { |_, windows| windows.empty? }
    end
  end

  def product_filter_backdated_windows(product_id:)
    @product_filter_backdated_windows ||= {}
    @product_filter_backdated_windows[product_id] ||= begin
      cards, first_rate_at = product_filter_cards(product_id:)

      cards.each_with_object({}) do |(filter_id, rate_card_id, starts_at, added_at, billing_timing), backdated|
        next unless added_at && first_rate_at.key?(rate_card_id)

        from = [starts_at, first_rate_at[rate_card_id]].max
        rank = ContractRateCard.backdated_rank(billing_timing:, added_at:)
        (backdated[filter_id] ||= []) << [from, added_at, rank] if from < added_at
      end
    end
  end

  # The contract's cards pricing a filter of the product, with their start, and the first rate of each rate card.
  def product_filter_cards(product_id:)
    @product_filter_cards ||= {}
    @product_filter_cards[product_id] ||= begin
      customer_timezone = customer.applicable_timezone
      cards = applied_rate_cards
        .joins(:rate_card)
        .where(rate_cards: {product_id:})
        .where.not(rate_cards: {product_filter_id: nil})
      first_rate_at = RateCardRate.where(organization_id:, rate_card_id: cards.reorder(nil).select(:rate_card_id))
        .reorder(nil)
        .group(:rate_card_id)
        .minimum(:effective_from)

      rows = cards
        .reorder("contract_rate_cards.created_at", "contract_rate_cards.id")
        .pluck(
          "rate_cards.product_filter_id", :rate_card_id, :effective_date, :billing_timezone,
          :added_to_active_contract_at, "rate_cards.billing_timing"
        )
        .map do |filter_id, rate_card_id, effective_date, billing_timezone, added_at, billing_timing|
          [filter_id, rate_card_id, effective_date.in_time_zone(billing_timezone || customer_timezone), added_at, billing_timing]
        end

      [rows, first_rate_at]
    end
  end

  def clip_windows(windows_by_filter, started_at:, ended_at:)
    windows_by_filter.each_with_object({}) do |(filter_id, windows), priced|
      clipped = windows.filter_map do |from, to, *rank|
        next if from > ended_at || (to && to <= started_at)

        [[from, started_at].max, (to if to && to <= ended_at), *rank]
      end
      priced[filter_id] = clipped.freeze if clipped.any?
    end.freeze
  end

  def pricing_windows(versions, first_rate_at)
    in_effect = versions.index_by(&:last).values.sort_by(&:last)

    windows = in_effect.each_with_index.filter_map do |(_, rate_card_id, starts_at), index|
      next unless first_rate_at.key?(rate_card_id)

      from = [starts_at, first_rate_at[rate_card_id]].max
      to = in_effect[index + 1]&.last
      [from, to] if to.nil? || from < to
    end

    # Versions pricing back to back form one window.
    windows.each_with_object([]) do |(from, to), merged|
      if merged.last && merged.last.last == from
        merged.last[1] = to
      else
        merged << [from, to]
      end
    end
  end

  def validate_code_unchanged
    if will_save_change_to_code?
      errors.add(:code, :value_is_not_editable)
    end
  end

  def validate_started_before_ended
    return if started_at.blank? || ended_at.blank?
    return if started_at <= ended_at

    errors.add(:ended_at, :must_be_after_started_at)
  end
end

# == Schema Information
#
# Table name: contracts
# Database name: primary
#
#  id                           :uuid             not null, primary key
#  awaiting_wallet_refresh      :boolean          default(FALSE), not null
#  billing_anchor_date          :date
#  canceled_at                  :datetime
#  code                         :string
#  consolidate_invoice          :boolean          default(TRUE), not null
#  currency                     :string
#  ended_at                     :datetime
#  name                         :string
#  payment_method_type          :enum             default("provider"), not null
#  purchase_order_number        :string
#  skip_invoice_custom_sections :boolean          default(FALSE), not null
#  started_at                   :datetime
#  status                       :enum             default("pending"), not null
#  sync_from_plan               :boolean
#  terminated_at                :datetime
#  created_at                   :datetime         not null
#  updated_at                   :datetime         not null
#  billing_entity_id            :uuid
#  catalog_plan_id              :uuid
#  customer_id                  :uuid             not null
#  external_id                  :string           not null
#  organization_id              :uuid             not null
#  payment_method_id            :uuid
#
# Indexes
#
#  index_contracts_by_cursor                                    (organization_id,created_at DESC,id DESC)
#  index_contracts_by_status_cursor                             (organization_id,status,created_at DESC,id DESC)
#  index_contracts_on_awaiting_wallet_refresh                   (id) WHERE (awaiting_wallet_refresh = true)
#  index_contracts_on_billing_entity_id                         (billing_entity_id)
#  index_contracts_on_catalog_plan_id                           (catalog_plan_id)
#  index_contracts_on_customer_id                               (customer_id)
#  index_contracts_on_live_external_id                          (organization_id,external_id,status) UNIQUE WHERE (status = ANY (ARRAY['draft'::contract_status, 'pending'::contract_status, 'active'::contract_status]))
#  index_contracts_on_organization_id                           (organization_id)
#  index_contracts_on_organization_id_and_external_id           (organization_id,external_id)
#  index_contracts_on_organization_id_external_id_code          (organization_id,external_id,code) UNIQUE
#  index_contracts_on_organization_id_external_id_gin_trgm_ops  (organization_id,external_id) USING gin
#  index_contracts_on_organization_id_name_gin_trgm_ops         (organization_id,name) USING gin
#  index_contracts_on_payment_method_id                         (payment_method_id)
#  index_contracts_on_started_at_pending                        (started_at) WHERE (status = 'pending'::contract_status)
#
# Foreign Keys
#
#  fk_rails_...  (billing_entity_id => billing_entities.id)
#  fk_rails_...  (catalog_plan_id => catalog_plans.id)
#  fk_rails_...  (customer_id => customers.id)
#  fk_rails_...  (organization_id => organizations.id)
#  fk_rails_...  (payment_method_id => payment_methods.id)
#
