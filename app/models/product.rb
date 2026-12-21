# frozen_string_literal: true

class Product < ApplicationRecord
  include PaperTrailTraceable
  include Discard::Model
  include CatalogAttachable
  include CatalogCodeFormat
  include IntegrationMappable
  include IndexedFilters

  PRODUCT_TYPES = {
    metered: "metered",
    fixed: "fixed"
  }.freeze

  self.discard_column = :deleted_at

  enum :product_type, PRODUCT_TYPES, validate: true

  belongs_to :organization
  belongs_to :product_category, -> { with_discarded }, optional: true, inverse_of: :products
  belongs_to :billable_metric, -> { with_discarded }, optional: true
  belongs_to :add_on, -> { with_discarded }, optional: true
  belongs_to :charge, -> { with_discarded }, optional: true

  has_many :filters, class_name: "ProductFilter", inverse_of: :product
  has_many :rate_cards
  has_many :plan_applied_rate_cards, through: :rate_cards
  has_many :contract_applied_rate_cards, through: :rate_cards
  has_many :contract_alerts,
    ->(product) { where(organization_id: product.organization_id) },
    class_name: "UsageMonitoring::ContractAlert"

  default_scope -> { kept }

  # Filters by product_category, treating "no category" as a selectable value:
  # with both, the chosen categories OR uncategorized; with only the flag,
  # uncategorized only; otherwise the chosen categories.
  scope :in_categories, ->(category_ids, include_uncategorized: false) {
    if category_ids.present? && include_uncategorized
      where(product_category_id: category_ids).or(where(product_category_id: nil))
    elsif include_uncategorized
      where(product_category_id: nil)
    else
      where(product_category_id: category_ids)
    end
  }

  validates :name, presence: true
  validates :code,
    presence: true,
    uniqueness: {scope: :organization_id, conditions: -> { where(deleted_at: nil) }}

  validate :validate_billable_metric_presence
  validate :validate_add_on_charge_exclusivity

  def self.ransackable_attributes(_auth_object = nil)
    %w[name code]
  end

  def invoice_name
    invoice_display_name.presence || name
  end

  def target_key
    "product-#{id}"
  end

  private

  def validate_billable_metric_presence
    has_billable_metric = billable_metric_id.present? || billable_metric.present?

    if metered? && !has_billable_metric
      errors.add(:billable_metric, :blank)
    elsif fixed? && has_billable_metric
      errors.add(:billable_metric, :present)
    end
  end

  def validate_add_on_charge_exclusivity
    return if add_on_id.blank? || charge_id.blank?

    errors.add(:base, :add_on_and_charge_mutually_exclusive)
  end
end

# == Schema Information
#
# Table name: products
# Database name: primary
#
#  id                   :uuid             not null, primary key
#  code                 :string           not null
#  deleted_at           :datetime
#  description          :text
#  invoice_display_name :string
#  name                 :string           not null
#  product_type         :enum             not null
#  created_at           :datetime         not null
#  updated_at           :datetime         not null
#  add_on_id            :uuid
#  billable_metric_id   :uuid
#  charge_id            :uuid
#  organization_id      :uuid             not null
#  product_category_id  :uuid
#
# Indexes
#
#  index_products_by_cursor                    (organization_id,created_at DESC,id DESC) WHERE (deleted_at IS NULL)
#  index_products_on_add_on_id                 (add_on_id)
#  index_products_on_billable_metric_id        (billable_metric_id)
#  index_products_on_charge_id                 (charge_id)
#  index_products_on_deleted_at                (deleted_at)
#  index_products_on_organization_id           (organization_id)
#  index_products_on_organization_id_and_code  (organization_id,code) UNIQUE WHERE (deleted_at IS NULL)
#  index_products_on_product_category_id       (product_category_id)
#
# Foreign Keys
#
#  fk_rails_...  (add_on_id => add_ons.id)
#  fk_rails_...  (billable_metric_id => billable_metrics.id)
#  fk_rails_...  (charge_id => charges.id)
#  fk_rails_...  (organization_id => organizations.id)
#  fk_rails_...  (product_category_id => product_categories.id)
#
