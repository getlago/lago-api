# frozen_string_literal: true

class ContractRateCard < ApplicationRecord
  include BillingPausable
  include PaperTrailTraceable
  include Discard::Model

  BILLING_SCOPES = {cycle: "cycle", segment: "segment"}.freeze

  BILLING_CLOCK_BATCH_SIZE = 50
  BILLING_CLOCK_PRELOADS = [
    {rate_card: [:rates, {product: :billable_metric}], rate_phases: :rate_override},
    :earliest_pending_periodic_operation,
    :latest_completed_periodic_operation
  ].freeze

  TERMINATION_BILLING_ACTIONS = BillingOperation::ACTION_TYPES.values_at(
    :close_fixed_arrears, :close_metered_arrears, :regroup_paid_fees
  ).freeze

  self.discard_column = :deleted_at
  # The billing clock moves on every scheduling and billing pass: versioned, it would push the
  # card's edits out of PaperTrail's version limit. Edits still snapshot it.
  self.paper_trail_options = paper_trail_options.merge(ignore: %w[next_billing_at])
  # The contract end date is the only end of a card; drop once released.
  self.ignored_columns += %w[ended_date]
  self.ignored_columns += %w[units]

  enum :billing_scope, BILLING_SCOPES, default: :cycle, prefix: true, validate: true

  attr_readonly :billing_timezone, :added_to_active_contract_at

  belongs_to :organization
  belongs_to :contract
  belongs_to :rate_card, -> { with_discarded }

  has_one :product, through: :rate_card
  has_one :earliest_pending_periodic_operation, ->(card) {
    periodic.pending.where(organization_id: card.organization_id).earliest_per_contract_rate_card
  }, class_name: "BillingOperation"
  has_one :latest_completed_periodic_operation, ->(card) {
    latest_periodic_per_card(organization_id: card.organization_id, action_type: card.periodic_billing_action).completed
  }, class_name: "BillingOperation"

  has_many :rate_phases, -> { order(:position) }
  has_many :terms, -> { order(:effective_date, :created_at, :id) }, class_name: "ContractRateCardTerm", inverse_of: :contract_rate_card
  has_many :billing_operations, inverse_of: :contract_rate_card
  has_many :units_changes, -> { units_changes.order(:billing_at) }, class_name: "BillingOperation"
  has_many :daily_usages
  has_many :fees

  default_scope -> { kept }

  # Only a priced card owes anything: a period with no price is not one to be paid for.
  scope :priced, -> { where(rate_card_id: RateCardRate.select(:rate_card_id)) }

  # Only a card that starts before its contract ends has a period to owe anything in. Bringing
  # the end forward, planned or by a termination, can leave one starting after it.
  scope :starting_before_contract_end, -> {
    joins(contract: {customer: :billing_entity}).where(
      "LEAST(contracts.ended_at, contracts.terminated_at) IS NULL OR " \
      "LEAST(contracts.ended_at, contracts.terminated_at) AT TIME ZONE 'UTC' > " \
      "(contract_rate_cards.effective_date::timestamp AT TIME ZONE #{Utils::Timezone.billing_timezone_sql})"
    )
  }

  scope :for_slice, ->(product_id, product_filter_id) {
    joins(:rate_card).where(rate_cards: {product_id:, product_filter_id:})
  }

  scope :due_for_billing, ->(timestamp) {
    priced
      .starting_before_contract_end
      .where(next_billing_at: ..timestamp)
      .merge(Contract.eligible_for_billing(timestamp))
      .where(customers: {deleted_at: nil})
  }

  validates :billing_anchor_date, presence: true
  # Only on create: nil means the schedule is exhausted, not that the card was made wrong.
  validates :next_billing_at, presence: true, on: :create
  validates :effective_date, presence: true
  validates :billing_timezone, timezone: true, allow_nil: true, on: :create
  validates :rate_card_id, uniqueness: {scope: :contract_id, conditions: -> { where(deleted_at: nil) }},
    if: :validate_rate_card_uniqueness?

  # Orders the cards pricing usage from before their addition (Contract#backdated_product_filters).
  def self.backdated_rank(billing_timing:, added_at:)
    [(billing_timing.to_s == "advance") ? 1 : 0, added_at.to_r]
  end

  # The fallback to the customer is transitional: it serves legacy cards saved before the timezone was captured.
  def applicable_billing_timezone
    billing_timezone || contract.customer.applicable_timezone
  end

  def initial_term
    terms.find(&:current_billing_cycle?)
  end

  def initial_units
    initial_term&.units || 0.to_d
  end

  def effective_date_in_billing_timezone
    effective_date.in_time_zone(applicable_billing_timezone)
  end

  # A contract can activate before the card's first local midnight. Show its starting units until then.
  def units_display_time
    starts_at = effective_date_in_billing_timezone
    contract.editable? ? starts_at : [starts_at, Time.current].max
  end

  # The saved effective date identifies a rounded start without consulting the customer's current timezone.
  def starts_on_next_billing_day?(started_at)
    return false unless billing_timezone && started_at

    local_start = started_at.in_time_zone(billing_timezone)
    local_start != local_start.beginning_of_day && effective_date == local_start.to_date.next_day
  end

  def cycle_closing_units?
    return false unless billing_scope_cycle?
    return false unless rate_card.arrears? && rate_card.product.metered?

    metric = rate_card.product.billable_metric
    metric.max_agg? || metric.latest_agg?
  end

  # Without an explicit contract anchor, a card inherits its contract's local start day, before
  # any rounding. A card starting after that day inherited it too, so an anchor on its own start
  # day was set on it. A card without a stored timezone starts with its contract: the customer's
  # current timezone may no longer give the day it was seeded on.
  def inherited_billing_anchor?(contract_billing_anchor_date, contract_started_at: nil)
    contract_start_day = contract_started_at.in_time_zone(billing_timezone).to_date if contract_started_at && billing_timezone
    default_anchor = contract_billing_anchor_date ||
      ((contract_start_day && effective_date > contract_start_day) ? contract_start_day : effective_date)
    billing_anchor_date == default_anchor
  end

  # NOTE: Metered advance billing has no periodic action unless it renews displayed recurring usage
  # or regroups paid fees. Otherwise, usage events trigger billing and this returns nil.
  def periodic_billing_action
    rate = rate_card
    product = rate.product
    actions = BillingOperation::ACTION_TYPES

    if product.fixed?
      case rate.billing_timing
      when "advance" then actions.fetch(:renew_fixed_advance)
      when "arrears" then actions.fetch(:close_fixed_arrears)
      end
    elsif rate.advance? && rate.display_on_invoice? && product.metered? && product.billable_metric&.recurring?
      actions.fetch(:renew_recurring_metered_advance)
    elsif rate.advance? && rate.regroup_paid_fees_invoice?
      actions.fetch(:regroup_paid_fees)
    elsif product.metered? && rate.arrears?
      actions.fetch(:close_metered_arrears)
    end
  end

  # Paid fees are regrouped when their coverage ends, whatever the terms' timing.
  def regroups_paid_fees?
    periodic_billing_action == BillingOperation::ACTION_TYPES.fetch(:regroup_paid_fees)
  end

  def needs_reconciliation?
    periodic_billing_action == BillingOperation::ACTION_TYPES.fetch(:renew_fixed_advance)
  end

  def requires_termination_billing?(timestamp:)
    next_billing_at.present? && timestamp < next_billing_at &&
      periodic_billing_action.in?(TERMINATION_BILLING_ACTIONS) &&
      effective_date_in_billing_timezone < [contract.billing_ends_at, timestamp].compact.min
  end

  def backdated_rank
    self.class.backdated_rank(billing_timing: rate_card.billing_timing, added_at: added_to_active_contract_at)
  end

  def starts_before_contract_end?
    contract.billing_ends_at.nil? || effective_date_in_billing_timezone < contract.billing_ends_at
  end

  def edit_error_code
    "contract_locked" unless contract.editable?
  end

  private

  # The partial unique index already protects an unchanged kept identity.
  def validate_rate_card_uniqueness?
    new_record? || discarded? || will_save_change_to_rate_card_id? || will_save_change_to_contract_id? || will_save_change_to_deleted_at?
  end
end

# == Schema Information
#
# Table name: contract_rate_cards
# Database name: primary
#
#  id                          :uuid             not null, primary key
#  added_to_active_contract_at :datetime
#  billing_anchor_date         :date             not null
#  billing_scope               :enum             default("cycle"), not null
#  billing_timezone            :string
#  deleted_at                  :datetime
#  effective_date              :date             not null
#  next_billing_at             :datetime
#  created_at                  :datetime         not null
#  updated_at                  :datetime         not null
#  contract_id                 :uuid             not null
#  organization_id             :uuid             not null
#  rate_card_id                :uuid             not null
#
# Indexes
#
#  index_contract_rate_cards_by_cursor                  (contract_id,created_at DESC,id DESC) WHERE (deleted_at IS NULL)
#  index_contract_rate_cards_on_contract_and_rate_card  (contract_id,rate_card_id) UNIQUE WHERE (deleted_at IS NULL)
#  index_contract_rate_cards_on_contract_id             (contract_id)
#  index_contract_rate_cards_on_deleted_at              (deleted_at)
#  index_contract_rate_cards_on_id_and_contract_id      (id,contract_id) UNIQUE
#  index_contract_rate_cards_on_next_billing_at         (next_billing_at) WHERE (deleted_at IS NULL)
#  index_contract_rate_cards_on_organization_id         (organization_id)
#  index_contract_rate_cards_on_rate_card_id            (rate_card_id)
#
# Foreign Keys
#
#  fk_rails_...  (contract_id => contracts.id)
#  fk_rails_...  (organization_id => organizations.id)
#  fk_rails_...  (rate_card_id => rate_cards.id)
#
