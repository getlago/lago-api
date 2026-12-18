# frozen_string_literal: true

class CatalogWallet < ApplicationRecord
  include CatalogWalletSettings

  # Every refresh moves the sync time: versioned, it would push the wallet's edits out of
  # PaperTrail's version limit. Edits still snapshot it.
  self.paper_trail_options = paper_trail_options.merge(ignore: %w[last_ongoing_balance_sync_at])

  attr_readonly :currency, :tax_application

  belongs_to :contract
  belongs_to :customer, -> { with_discarded }

  has_many :credit_allocations, class_name: "CatalogWalletCreditAllocation"
  has_many :transactions, class_name: "CatalogWalletTransaction", inverse_of: :catalog_wallet
  has_many :alerts, class_name: "UsageMonitoring::CatalogWalletAlert", dependent: :delete_all, inverse_of: :catalog_wallet

  scope :in_spending_order, -> {
    order(arel_table[:tax_application].not_eq(TAX_APPLICATIONS[:tax_on_purchase]), :priority, :created_at, :id)
  }
  scope :not_terminated, -> { where(terminated_at: nil) }

  validates :code, uniqueness: {scope: :contract_id, conditions: -> { where(deleted_at: nil) }}, if: :will_save_change_to_code?
  validate :validate_currency_matches_contract, if: -> { currency_changed? || contract_id_changed? }

  # Its alerts seed the lines already in alarm only once it holds money: at 0 every balance line is in alarm
  def funded?
    balance_cents.positive?
  end

  # Before the ongoing balance is first computed its column holds a default, while with no usage deducted yet the
  # ongoing balance is the balance itself
  def current_ongoing_balance_cents
    last_ongoing_balance_sync_at? ? ongoing_balance_cents : balance_cents
  end

  private

  # A contract is invoiced in one currency, so a wallet in another one could never pay.
  def validate_currency_matches_contract
    if contract && self.class.currency_list.include?(currency) && currency != contract.currency
      errors.add(:currency, :currency_does_not_match)
    end
  end
end

# == Schema Information
#
# Table name: catalog_wallets
# Database name: primary
#
#  id                           :uuid             not null, primary key
#  balance_cents                :bigint           default(0), not null
#  code                         :string           not null
#  currency                     :string           not null
#  deleted_at                   :datetime
#  invoice_display_name         :string
#  last_ongoing_balance_sync_at :datetime
#  name                         :string
#  ongoing_balance_cents        :bigint           default(0), not null
#  priority                     :integer          default(50), not null
#  tax_application              :enum             default("tax_on_consumption"), not null
#  terminated_at                :datetime
#  top_up_max_amount_cents      :bigint
#  top_up_min_amount_cents      :bigint
#  created_at                   :datetime         not null
#  updated_at                   :datetime         not null
#  contract_id                  :uuid             not null
#  customer_id                  :uuid             not null
#  organization_id              :uuid             not null
#
# Indexes
#
#  index_catalog_wallets_by_cursor                (contract_id,created_at DESC,id DESC) WHERE (deleted_at IS NULL)
#  index_catalog_wallets_on_contract_id           (contract_id)
#  index_catalog_wallets_on_contract_id_and_code  (contract_id,code) UNIQUE WHERE (deleted_at IS NULL)
#  index_catalog_wallets_on_customer_id           (customer_id)
#  index_catalog_wallets_on_organization_id       (organization_id)
#
# Foreign Keys
#
#  fk_rails_...  (contract_id => contracts.id)
#  fk_rails_...  (customer_id => customers.id)
#  fk_rails_...  (organization_id => organizations.id)
#
