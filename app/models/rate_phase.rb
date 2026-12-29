# frozen_string_literal: true

class RatePhase < ApplicationRecord
  include PaperTrailTraceable
  include Discard::Model
  include CatalogCodeFormat

  self.discard_column = :deleted_at

  belongs_to :organization
  belongs_to :plan_rate_card, optional: true
  belongs_to :contract_rate_card, optional: true
  belongs_to :rate_override, optional: true

  default_scope -> { kept }

  validates :code, presence: true
  validates :code,
    uniqueness: {scope: :plan_rate_card_id, conditions: -> { where(deleted_at: nil) }},
    if: :plan_rate_card_id?
  validates :code,
    uniqueness: {scope: :contract_rate_card_id, conditions: -> { where(deleted_at: nil) }},
    if: :contract_rate_card_id?
  validates :position, presence: true, numericality: {greater_than: 0}
  # nil = indefinite (terminal) phase; a zero-cycle phase would never bill.
  validates :billing_interval_cycle_count, numericality: {greater_than: 0}, allow_nil: true
  validates :rate_override_id, uniqueness: {conditions: -> { where(deleted_at: nil) }}, allow_nil: true

  validates_with ParentPresenceValidator, parents: %i[plan_rate_card contract_rate_card], error: :exactly_one_parent_required

  # Positions arrive as integers (GraphQL, JSON numbers) or strings (REST). A
  # boolean, a decimal or a stray word is not a position: nil, never coerced.
  def self.parse_position(value)
    case value
    when Integer then value
    when String then Integer(value, 10, exception: false)
    end
  end
end

# == Schema Information
#
# Table name: rate_phases
# Database name: primary
#
#  id                           :uuid             not null, primary key
#  billing_interval_cycle_count :integer
#  code                         :string           not null
#  deleted_at                   :datetime
#  name                         :string
#  position                     :integer          not null
#  created_at                   :datetime         not null
#  updated_at                   :datetime         not null
#  contract_rate_card_id        :uuid
#  organization_id              :uuid             not null
#  plan_rate_card_id            :uuid
#  rate_override_id             :uuid
#
# Indexes
#
#  index_rate_phases_on_contract_rate_card_id               (contract_rate_card_id)
#  index_rate_phases_on_contract_rate_card_id_and_code      (contract_rate_card_id,code) UNIQUE WHERE ((contract_rate_card_id IS NOT NULL) AND (deleted_at IS NULL))
#  index_rate_phases_on_contract_rate_card_id_and_position  (contract_rate_card_id,position) UNIQUE WHERE ((contract_rate_card_id IS NOT NULL) AND (deleted_at IS NULL))
#  index_rate_phases_on_deleted_at                          (deleted_at)
#  index_rate_phases_on_organization_id                     (organization_id)
#  index_rate_phases_on_plan_rate_card_id                   (plan_rate_card_id)
#  index_rate_phases_on_plan_rate_card_id_and_code          (plan_rate_card_id,code) UNIQUE WHERE ((plan_rate_card_id IS NOT NULL) AND (deleted_at IS NULL))
#  index_rate_phases_on_plan_rate_card_id_and_position      (plan_rate_card_id,position) UNIQUE WHERE ((plan_rate_card_id IS NOT NULL) AND (deleted_at IS NULL))
#  index_rate_phases_on_rate_override_id                    (rate_override_id) UNIQUE WHERE ((rate_override_id IS NOT NULL) AND (deleted_at IS NULL))
#  index_rate_phases_on_rate_override_id_all                (rate_override_id) WHERE (rate_override_id IS NOT NULL)
#
# Foreign Keys
#
#  fk_rails_...  (contract_rate_card_id => contract_rate_cards.id)
#  fk_rails_...  (organization_id => organizations.id)
#  fk_rails_...  (plan_rate_card_id => plan_rate_cards.id)
#  fk_rails_...  (rate_override_id => rate_overrides.id)
#
