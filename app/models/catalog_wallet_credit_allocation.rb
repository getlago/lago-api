# frozen_string_literal: true

class CatalogWalletCreditAllocation < ApplicationRecord
  include BillingPausable
  include CreditAllocationRule

  # The grant clock moves on every recompute: versioned, it would push edits out of PaperTrail's version limit.
  self.paper_trail_options = paper_trail_options.merge(ignore: %w[next_grant_at])

  belongs_to :catalog_wallet, -> { with_discarded }

  has_many :transactions, class_name: "CatalogWalletTransaction", foreign_key: :credit_allocation_id, inverse_of: :credit_allocation

  scope :due_for_grant, ->(timestamp) { billing_cycle.where(next_grant_at: ..timestamp) }

  scope :with_granted_billing_cycles, -> {
    grants = CatalogWalletTransaction.counted_grants
      .where(CatalogWalletTransaction.arel_table[:credit_allocation_id].eq(arel_table[:id]))
      .select(Arel.star.count)

    select(arel_table[Arel.star], Arel::Nodes::Grouping.new(grants.arel).as("granted_billing_cycles"))
  }

  validates :code, uniqueness: {scope: :catalog_wallet_id, conditions: -> { where(deleted_at: nil) }}

  # Grants settled or pending: the count that `with_granted_billing_cycles` preloads, or a query when it is absent.
  # Not memoized, so a grant made after a first read is counted: callers that read it twice cache it themselves.
  def granted_billing_cycles
    if ongoing_balance?
      nil
    elsif has_attribute?(:granted_billing_cycles)
      self[:granted_billing_cycles]
    else
      transactions.counted_grants.count
    end
  end

  def remaining_billing_cycles(granted = granted_billing_cycles)
    if billing_cycles.nil? || granted.nil?
      nil
    else
      [billing_cycles - granted, 0].max
    end
  end
end

# == Schema Information
#
# Table name: catalog_wallet_credit_allocations
# Database name: primary
#
#  id                                  :uuid             not null, primary key
#  billing_cycles                      :integer
#  code                                :string           not null
#  credit_amount_cents                 :bigint           not null
#  deleted_at                          :datetime
#  invoice_requires_successful_payment :boolean
#  next_grant_at                       :datetime
#  priority                            :integer          default(50), not null
#  purchase_amount_cents               :bigint
#  threshold_amount_cents              :bigint
#  trigger                             :enum             not null
#  created_at                          :datetime         not null
#  updated_at                          :datetime         not null
#  catalog_wallet_id                   :uuid             not null
#  organization_id                     :uuid             not null
#  product_filter_id                   :uuid
#  product_id                          :uuid
#
# Indexes
#
#  index_catalog_wallet_credit_allocations_on_catalog_wallet_id  (catalog_wallet_id)
#  index_catalog_wallet_credit_allocations_on_next_grant_at      (next_grant_at) WHERE (deleted_at IS NULL)
#  index_catalog_wallet_credit_allocations_on_organization_id    (organization_id)
#  index_catalog_wallet_credit_allocations_on_product_filter_id  (product_filter_id) WHERE (product_filter_id IS NOT NULL)
#  index_catalog_wallet_credit_allocations_on_product_id         (product_id) WHERE (product_id IS NOT NULL)
#  index_catalog_wallet_credit_allocations_on_wallet_and_code    (catalog_wallet_id,code) UNIQUE WHERE (deleted_at IS NULL)
#  index_catalog_wallet_credit_allocations_one_ongoing_balance   (catalog_wallet_id) UNIQUE WHERE ((trigger = 'ongoing_balance'::catalog_wallet_credit_allocation_trigger) AND (deleted_at IS NULL))
#
# Foreign Keys
#
#  fk_rails_...  (catalog_wallet_id => catalog_wallets.id)
#  fk_rails_...  (organization_id => organizations.id)
#  fk_rails_...  (product_filter_id => product_filters.id)
#  fk_rails_...  (product_id => products.id)
#
