# frozen_string_literal: true

class Tax < ApplicationRecord
  include PaperTrailTraceable
  include Discard::Model

  ORDERS = %w[name rate].freeze

  self.discard_column = :deleted_at

  has_many :applied_taxes, class_name: "Customer::AppliedTax", dependent: :destroy
  has_many :customers, through: :applied_taxes

  has_many :billing_entities_taxes, class_name: "BillingEntity::AppliedTax", dependent: :destroy
  has_many :billing_entities, through: :billing_entities_taxes
  has_many :draft_fee_taxes, -> { joins(fee: :invoice).where(invoices: {status: :draft}) }, class_name: "Fee::AppliedTax", dependent: :destroy
  has_many :fees_taxes, class_name: "Fee::AppliedTax"
  has_many :fees, through: :fees_taxes
  has_many :draft_invoice_taxes, -> { joins(:invoice).where(invoices: {status: :draft}) }, class_name: "Invoice::AppliedTax", dependent: :destroy
  has_many :invoices_taxes, class_name: "Invoice::AppliedTax"
  has_many :invoices, through: :invoices_taxes
  has_many :credit_notes_taxes, class_name: "CreditNote::AppliedTax", dependent: :destroy
  has_many :credit_notes, through: :credit_notes_taxes
  has_many :add_ons_taxes, class_name: "AddOn::AppliedTax", dependent: :destroy
  has_many :add_ons, through: :add_ons_taxes
  has_many :plans_taxes, class_name: "Plan::AppliedTax", dependent: :destroy
  has_many :plans, through: :plans_taxes
  has_many :catalog_plans, through: :plans_taxes
  has_many :charges_taxes, class_name: "Charge::AppliedTax", dependent: :destroy
  has_many :charges, through: :charges_taxes
  has_many :commitments_taxes, class_name: "Commitment::AppliedTax", dependent: :destroy
  has_many :commitments, through: :commitments_taxes
  has_many :fixed_charges_taxes, class_name: "FixedCharge::AppliedTax", dependent: :destroy
  has_many :fixed_charges, through: :fixed_charges_taxes
  has_many :rate_cards_taxes, class_name: "RateCard::AppliedTax", dependent: :destroy
  has_many :rate_cards, through: :rate_cards_taxes
  has_many :catalog_wallet_applied_taxes, dependent: :destroy

  belongs_to :organization

  default_scope -> { kept }

  scope :applied_to_organization, -> { where(applied_to_organization: true) }
  scope :applied_to_billing_entity, ->(billing_entity) {
    joins(:billing_entities_taxes).where(billing_entities_taxes: {billing_entity_id: billing_entity.id})
  }

  validates :name, :rate, presence: true
  validates :code, presence: true, uniqueness: {scope: :organization_id, conditions: -> { where(deleted_at: nil) }}

  def self.ransackable_attributes(_auth_object = nil)
    %w[name code]
  end

  # Counts, per tax, the kept customers of the organization linked directly to it, plus the kept customers
  # without any own tax of the billing entities it applies to. Taxes without customers are left out.
  # Links are counted on customers_taxes alone, then the links of discarded customers are subtracted,
  # so neither side scans the organization's customers whatever the join plan.
  def self.customers_counts(organization_id:, tax_ids:)
    links = Customer::AppliedTax.where(organization_id:, tax_id: tax_ids).reorder(nil)
    direct_counts = links.group(:tax_id).count
    discarded_counts = links
      .joins("INNER JOIN customers ON customers.id = customers_taxes.customer_id")
      .where("customers.organization_id = ? AND customers.deleted_at IS NOT NULL", organization_id)
      .group(:tax_id)
      .count
    billing_entity_counts = billing_entity_customers_without_tax(organization_id:, tax_ids:)
      .reorder(nil)
      .group("billing_entities_taxes.tax_id")
      .count

    counts = direct_counts.merge(billing_entity_counts) { |_tax_id, direct, billing_entity| direct + billing_entity }
    discarded_counts.each { |tax_id, discarded| counts[tax_id] -= discarded }
    counts.select { |_tax_id, count| count.positive? }
  end

  # Kept customers of the organization that have no own tax and belong to a kept billing entity carrying
  # one of the taxes, which then applies to them by default. A customer appears once per matching tax.
  def self.billing_entity_customers_without_tax(organization_id:, tax_ids:)
    Customer.where(organization_id:)
      .joins("INNER JOIN billing_entities ON billing_entities.id = customers.billing_entity_id AND billing_entities.deleted_at IS NULL")
      .joins("INNER JOIN billing_entities_taxes ON billing_entities_taxes.billing_entity_id = customers.billing_entity_id")
      .where(billing_entities_taxes: {tax_id: tax_ids})
      .where.not(Customer::AppliedTax.where("customers_taxes.customer_id = customers.id").arel.exists)
  end

  def applicable_customers
    # return customers if the tax is not applied to any billing entity (tax is attached only to customers)
    return customers if billing_entities.empty?

    # NOTE: When applied to a billing_entity
    #       customer list = customer without tax in billing_entities with this tax (tax used as default) +
    #                       customer attached to the current tax
    customers_without_taxes_query = self.class.billing_entity_customers_without_tax(organization_id:, tax_ids: [id])
    organization.customers.where(id: customers_without_taxes_query.select(:id))
      .or(organization.customers.where(id: customers.select(:id)))
  end
end

# == Schema Information
#
# Table name: taxes
# Database name: primary
#
#  id                      :uuid             not null, primary key
#  applied_to_organization :boolean          default(FALSE), not null
#  auto_generated          :boolean          default(FALSE), not null
#  code                    :string           not null
#  deleted_at              :datetime
#  description             :string
#  name                    :string           not null
#  rate                    :float            default(0.0), not null
#  created_at              :datetime         not null
#  updated_at              :datetime         not null
#  organization_id         :uuid             not null
#
# Indexes
#
#  idx_unique_tax_code_per_organization  (code,organization_id) UNIQUE WHERE (deleted_at IS NULL)
#  index_taxes_by_cursor                 (organization_id,created_at DESC,id DESC) WHERE (deleted_at IS NULL)
#  index_taxes_on_organization_id        (organization_id)
#
# Foreign Keys
#
#  fk_rails_...  (organization_id => organizations.id)
#
