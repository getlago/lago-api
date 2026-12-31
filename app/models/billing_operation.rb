# frozen_string_literal: true

class BillingOperation < ApplicationRecord
  PERIODIC_ACTIONS = {
    "renew_fixed_advance" => "Bill fixed fees when their service coverage starts",
    "close_fixed_arrears" => "Bill fixed fees when their service coverage ends",
    "close_metered_arrears" => "Bill usage when its service coverage ends",
    "renew_recurring_metered_advance" => "Bill recurring metered usage at advance renewal",
    "regroup_paid_fees" => "Group paid advance fees onto an invoice when their service coverage ends"
  }.freeze

  ACTION_TYPES = (PERIODIC_ACTIONS.keys + ["reconcile_advance_coverage"]).index_by(&:to_sym).freeze
  ADVANCE_RENEWALS = ACTION_TYPES.values_at(:renew_fixed_advance, :renew_recurring_metered_advance).freeze

  UNITS_ADJUSTMENT_REASONS = %w[contract_units_change contract_termination].freeze

  REASONS = {
    contract_activation: "contract_activation",
    periodic_continuation: "periodic_continuation",
    contract_units_change: "contract_units_change",
    late_payment: "late_payment",
    rate_change: "rate_change",
    configuration_change: "configuration_change",
    contract_termination: "contract_termination"
  }.freeze

  CANCELLATION_REASONS = {
    rate_change: "rate_change",
    contract_termination: "contract_termination"
  }.freeze

  enum :reason, REASONS, validate: true
  enum :cancellation_reason, CANCELLATION_REASONS, prefix: true, validate: {allow_nil: true}

  belongs_to :organization
  belongs_to :customer, -> { with_discarded }
  belongs_to :contract_rate_card, -> { with_discarded }
  belongs_to :invoice, optional: true
  has_many :segments, -> { order(:position) }, class_name: "BillingOperationSegment", inverse_of: :billing_operation

  # Several priced renewals can share one cycle and its reconciliation history.
  has_many :reconciliations, ->(operation) {
    where(organization_id: operation.organization_id, target_cycle_started_at: operation.target_cycle_started_at,
      action_type: "reconcile_advance_coverage").order(:billing_at, :created_at, :id)
  }, class_name: "BillingOperation", foreign_key: :contract_rate_card_id, primary_key: :contract_rate_card_id, inverse_of: false

  scope :pending, -> { where(processed_at: nil, cancelled_at: nil) }
  scope :completed, -> { where.not(processed_at: nil) }
  scope :periodic, -> { where(action_type: PERIODIC_ACTIONS.keys).where.not(reason: :late_payment) }
  scope :fixed_advance_renewals, -> { periodic.where(action_type: "renew_fixed_advance") }
  scope :reconciliation_sources, ->(at:) {
    fixed_advance_renewals.where(cancelled_at: nil, created_at: ..at)
      .where("processed_at IS NULL OR processed_at >= ?", at)
      .order(:target_cycle_started_at, :billing_at, :id)
  }
  scope :to_cancel_on_termination, ->(timestamp:, effective_end:, include_renewals:) {
    # Late payments recover billed coverage even if scheduled after the termination timestamp.
    future = pending.where.not(reason: :late_payment).where("billing_at > ?", timestamp)
    if include_renewals
      renewals = pending.periodic.where(action_type: ADVANCE_RENEWALS)
      future.or(renewals.where("coverage_ended_at > ?", effective_end))
    else
      future
    end
  }
  scope :latest_periodic_per_card, ->(organization_id:, action_type:) {
    periodic.where(organization_id:, action_type:, cancelled_at: nil)
      .select("DISTINCT ON (billing_operations.contract_rate_card_id) billing_operations.*")
      .order(:contract_rate_card_id, billing_at: :desc, created_at: :desc, id: :desc)
  }
  scope :due_for_processing, ->(timestamp) { pending.where(billing_at: ..timestamp) }
  scope :units_changes, -> { where(action_type: "reconcile_advance_coverage", reason: "contract_units_change") }
  # A termination replacement is billable, but only the original change belongs in units history.
  scope :units_adjustments, -> { where(action_type: "reconcile_advance_coverage", reason: UNITS_ADJUSTMENT_REASONS) }
  scope :advance_coverage, -> { fixed_advance_renewals.or(units_adjustments) }
  scope :missing_coverage, -> { where(coverage_started_at: nil).or(where(coverage_ended_at: nil)) }
  scope :processable, -> { where(action_type: PERIODIC_ACTIONS.keys).or(units_adjustments) }
  scope :earliest_per_contract_rate_card, -> {
    select("DISTINCT ON (billing_operations.contract_rate_card_id) billing_operations.*")
      .reorder(:contract_rate_card_id, :billing_at,
        Arel.sql("CASE WHEN billing_operations.action_type = 'reconcile_advance_coverage' THEN 1 ELSE 0 END"), :created_at, :id)
  }

  validates :action_type, inclusion: {in: ACTION_TYPES.values}
  validates :billing_at, :target_cycle_started_at, :coverage_started_at, :coverage_ended_at, presence: true
  validates :cycle_duration_in_days, numericality: {only_integer: true, greater_than: 0}, allow_nil: true
  validates :coverage_ended_at, comparison: {greater_than: :coverage_started_at}, if: -> { coverage_started_at.present? && coverage_ended_at.present? }
  validate :validate_identity, if: :identity_changed?
  validate :validate_state
  validates :units, numericality: {greater_than_or_equal_to: 0}, if: :units_adjustment?
  validate :validate_units_adjustment_immutability, if: :persisted_units_adjustment?

  def self.latest_periodic_by_card(cards, organization_id:, through:)
    history = cards.group_by(&:periodic_billing_action).filter_map do |action_type, group|
      latest_periodic_per_card(organization_id:, action_type:).where(contract_rate_card_id: group.map(&:id)) if action_type
    end
    return {} if history.empty?

    history.reduce(:or).where(billing_at: ..through).index_by(&:contract_rate_card_id)
  end

  def due_for_processing?(timestamp:)
    processed_at.nil? && cancelled_at.nil? && billing_at <= timestamp
  end

  def cycle_coverage_window = coverage_started_at...coverage_ended_at

  # A failed scheduling pass may have rolled back a renewal due before this change.
  def waiting_for_renewal?(first_in_batch: nil)
    return false unless units_adjustment?
    return false if first_in_batch&.action_type == "renew_fixed_advance" && first_in_batch.cycle_coverage_window.cover?(billing_at)

    contract_rate_card.needs_reconciliation? && contract_rate_card.next_billing_at && contract_rate_card.next_billing_at <= billing_at
  end

  def units_adjustment?
    action_type == "reconcile_advance_coverage" && reason.in?(UNITS_ADJUSTMENT_REASONS)
  end

  def units_change?
    action_type == "reconcile_advance_coverage" && reason == "contract_units_change"
  end

  private

  def persisted_units_adjustment?
    persisted? && action_type_in_database == "reconcile_advance_coverage" &&
      reason_in_database.in?(UNITS_ADJUSTMENT_REASONS)
  end

  def validate_units_adjustment_immutability
    %w[units billing_at target_cycle_started_at contract_rate_card_id customer_id organization_id action_type reason].each do |attribute|
      errors.add(attribute, :readonly) if will_save_change_to_attribute?(attribute)
    end
  end

  def validate_identity
    return if contract_rate_card_id.blank? || customer_id.blank? || organization_id.blank?

    rate_card = contract_rate_card
    linked_customer = customer
    unless rate_card
      errors.add(:contract_rate_card, :invalid)
      return
    end
    unless linked_customer
      errors.add(:customer, :invalid)
      return
    end

    errors.add(:customer, :invalid) unless rate_card.contract&.customer_id == customer_id
    errors.add(:organization, :invalid) unless rate_card.organization_id == organization_id && linked_customer.organization_id == organization_id

    assigned_invoice = invoice if invoice_id.present? || association(:invoice).loaded?
    if assigned_invoice
      errors.add(:invoice, :invalid) unless assigned_invoice.organization_id == organization_id && assigned_invoice.customer_id == customer_id
    elsif invoice_id.present?
      errors.add(:invoice, :invalid)
    end
  end

  def identity_changed?
    new_record? || will_save_change_to_organization_id? || will_save_change_to_customer_id? ||
      will_save_change_to_contract_rate_card_id? || will_save_change_to_invoice_id? ||
      (association(:invoice).loaded? && invoice.present? && invoice.new_record?)
  end

  def validate_state
    if cancelled_at.present? != cancellation_reason.present?
      errors.add(:cancelled_at, :invalid)
    end

    if cancelled_at.present? && processed_at.present?
      errors.add(:processed_at, :invalid)
    end
  end
end

# == Schema Information
#
# Table name: billing_operations
# Database name: primary
#
#  id                      :uuid             not null, primary key
#  action_type             :string           not null
#  billing_at              :datetime         not null
#  cancellation_reason     :enum
#  cancelled_at            :datetime
#  coverage_ended_at       :datetime
#  coverage_started_at     :datetime
#  cycle_duration_in_days  :integer
#  processed_at            :datetime
#  reason                  :enum             not null
#  target_cycle_started_at :datetime         not null
#  units                   :decimal(, )
#  created_at              :datetime         not null
#  updated_at              :datetime         not null
#  contract_rate_card_id   :uuid             not null
#  customer_id             :uuid             not null
#  invoice_id              :uuid
#  organization_id         :uuid             not null
#
# Indexes
#
#  index_billing_operations_on_contract_rate_card_id      (contract_rate_card_id)
#  index_billing_operations_on_customer_id                (customer_id)
#  index_billing_operations_on_invoice_id                 (invoice_id)
#  index_billing_operations_on_organization_id            (organization_id)
#  index_pending_billing_operations_on_card_and_date      (contract_rate_card_id,billing_at) WHERE ((processed_at IS NULL) AND (cancelled_at IS NULL))
#  index_pending_billing_operations_on_org_and_date       (organization_id,billing_at,id) WHERE ((processed_at IS NULL) AND (cancelled_at IS NULL))
#  index_pending_billing_operations_on_org_customer_date  (organization_id,customer_id,billing_at,id) WHERE ((processed_at IS NULL) AND (cancelled_at IS NULL))
#  index_pending_units_reconciliations                    (billing_at,customer_id) WHERE ((processed_at IS NULL) AND (cancelled_at IS NULL) AND (reason = 'contract_units_change'::billing_operation_reason))
#  index_units_reconciliation_history                     (contract_rate_card_id,billing_at) UNIQUE WHERE (reason = 'contract_units_change'::billing_operation_reason)
#
# Foreign Keys
#
#  fk_rails_...  (contract_rate_card_id => contract_rate_cards.id)
#  fk_rails_...  (customer_id => customers.id)
#  fk_rails_...  (invoice_id => invoices.id)
#  fk_rails_...  (organization_id => organizations.id)
#
