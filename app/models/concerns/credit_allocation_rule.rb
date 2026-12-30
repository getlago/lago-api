# frozen_string_literal: true

module CreditAllocationRule
  extend ActiveSupport::Concern

  TRIGGERS = {
    billing_cycle: "billing_cycle",
    ongoing_balance: "ongoing_balance"
  }.freeze

  included do
    include PaperTrailTraceable
    include Discard::Model
    include CatalogCodeFormat

    self.discard_column = :deleted_at

    belongs_to :organization
    belongs_to :product, -> { with_discarded }, optional: true
    belongs_to :product_filter, -> { with_discarded }, optional: true

    enum :trigger, TRIGGERS, validate: true

    validates :code, presence: true, length: {maximum: 255}
    validates :credit_amount_cents, numericality: {only_integer: true, greater_than: 0}
    validates :priority, inclusion: {in: 1..CatalogWalletSettings::LOWEST_PRIORITY}
    validates :billing_cycles, numericality: {only_integer: true, greater_than: 0}, allow_nil: true
    validates :threshold_amount_cents, :purchase_amount_cents,
      numericality: {only_integer: true, greater_than_or_equal_to: 0},
      allow_nil: true
    validates :threshold_amount_cents, :purchase_amount_cents, presence: true, if: :ongoing_balance?
    validates :invoice_requires_successful_payment, inclusion: {in: [true, false]}, if: :ongoing_balance?
    validates :product, :product_filter, :billing_cycles, absence: true, if: :ongoing_balance?
    validates :threshold_amount_cents, :purchase_amount_cents, absence: true, if: :billing_cycle?
    validates :invoice_requires_successful_payment, exclusion: {in: [true, false], message: :present}, if: :billing_cycle?
    validates_with ParentPresenceValidator,
      parents: %i[product product_filter],
      error: :exactly_one_source_required,
      if: :billing_cycle?

    # The billing_cycle credit allocations on the slice a rate card prices. One on a filter stores only its filter.
    scope :naming_slice_of, ->(rate_card) {
      slice = if rate_card.product_filter_id
        {product_filter_id: rate_card.product_filter_id}
      else
        {product_id: rate_card.product_id, product_filter_id: nil}
      end

      billing_cycle.where(slice)
    }

    default_scope -> { kept }
  end

  class_methods do
    def ransackable_attributes(_auth_object = nil)
      %w[code]
    end
  end

  def product_code = (product || product_filter&.product)&.code

  def product_filter_code = product_filter&.code
end
