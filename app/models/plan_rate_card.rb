# frozen_string_literal: true

class PlanRateCard < ApplicationRecord
  include PaperTrailTraceable
  include Discard::Model

  BILLING_SCOPES = {cycle: "cycle", segment: "segment"}.freeze

  self.discard_column = :deleted_at

  enum :billing_scope, BILLING_SCOPES, default: :cycle, prefix: true, validate: true

  belongs_to :organization
  belongs_to :catalog_plan, -> { with_discarded }
  belongs_to :rate_card, -> { with_discarded }

  has_one :product, through: :rate_card

  has_many :rate_phases, -> { order(:position) }

  default_scope -> { kept }

  scope :priced, -> { where(rate_card_id: RateCardRate.select(:rate_card_id)) }

  scope :for_slice, ->(product_id, product_filter_id) {
    joins(:rate_card).where(rate_cards: {product_id:, product_filter_id:})
  }

  validates :rate_card_id, uniqueness: {scope: :catalog_plan_id, conditions: -> { where(deleted_at: nil) }}
  validates :units, numericality: {greater_than_or_equal_to: 0}, allow_nil: true

  def edit_error_code
    "plan_locked" if catalog_plan.attached_to_contracts?
  end
end

# == Schema Information
#
# Table name: plan_rate_cards
# Database name: primary
#
#  id              :uuid             not null, primary key
#  billing_scope   :enum             default("cycle"), not null
#  deleted_at      :datetime
#  units           :decimal(, )
#  created_at      :datetime         not null
#  updated_at      :datetime         not null
#  catalog_plan_id :uuid
#  organization_id :uuid             not null
#  rate_card_id    :uuid             not null
#
# Indexes
#
#  index_plan_rate_cards_by_cursor                            (catalog_plan_id,created_at DESC,id DESC) WHERE (deleted_at IS NULL)
#  index_plan_rate_cards_on_catalog_plan_id                   (catalog_plan_id) WHERE (catalog_plan_id IS NOT NULL)
#  index_plan_rate_cards_on_catalog_plan_id_and_rate_card_id  (catalog_plan_id,rate_card_id) UNIQUE WHERE (deleted_at IS NULL)
#  index_plan_rate_cards_on_deleted_at                        (deleted_at)
#  index_plan_rate_cards_on_organization_id                   (organization_id)
#  index_plan_rate_cards_on_rate_card_id                      (rate_card_id)
#
# Foreign Keys
#
#  fk_rails_...  (catalog_plan_id => catalog_plans.id)
#  fk_rails_...  (organization_id => organizations.id)
#  fk_rails_...  (rate_card_id => rate_cards.id)
#
