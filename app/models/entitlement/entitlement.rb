# frozen_string_literal: true

module Entitlement
  class Entitlement < ApplicationRecord
    include Discard::Model

    self.discard_column = :deleted_at

    belongs_to :organization
    belongs_to :feature, class_name: "Entitlement::Feature", foreign_key: :entitlement_feature_id
    belongs_to :plan, optional: true
    belongs_to :catalog_plan, optional: true
    belongs_to :subscription, optional: true
    belongs_to :contract, optional: true
    has_many :values, class_name: "Entitlement::EntitlementValue", foreign_key: :entitlement_entitlement_id, inverse_of: :entitlement, dependent: :destroy

    default_scope -> { kept }

    # Newest first, ties by id, as Feature#ordered_privileges.
    scope :newest_first, -> { order(created_at: :desc, id: :asc) }
    # How a catalog plan's entitlements are listed, newest first with their values preloaded. The join drops
    # the entitlements of a discarded feature.
    scope :listed_for_catalog_plan, -> { joins(:feature).includes(:catalog_plan, :feature, values: :privilege).newest_first }
    # The join hides the entitlement of a discarded feature, so lookups by code answer it not found.
    scope :for_feature_code, ->(code) { joins(:feature).where(entitlement_features: {code:}) }

    validates_with ParentPresenceValidator,
      parents: %i[plan catalog_plan subscription contract],
      error: "one_of_plan_or_subscription_required"

    # The catalog plan or the legacy plan the entitlement belongs to, nil for a subscription entitlement.
    def owner_plan
      catalog_plan || plan
    end

    # Newest privilege first, ties by privilege id, as Feature#ordered_privileges. Sorted in Ruby so that a
    # preloaded `values: :privilege` is not queried again; values of a discarded privilege are left out.
    def ordered_kept_values
      values.select(&:privilege)
        .sort { |a, b| [b.privilege.created_at, a.privilege.id] <=> [a.privilege.created_at, b.privilege.id] }
    end
  end
end

# == Schema Information
#
# Table name: entitlement_entitlements
# Database name: primary
#
#  id                     :uuid             not null, primary key
#  deleted_at             :datetime
#  created_at             :datetime         not null
#  updated_at             :datetime         not null
#  catalog_plan_id        :uuid
#  contract_id            :uuid
#  entitlement_feature_id :uuid             not null
#  organization_id        :uuid             not null
#  plan_id                :uuid
#  subscription_id        :uuid
#
# Indexes
#
#  idx_unique_feature_per_catalog_plan                       (entitlement_feature_id,catalog_plan_id) UNIQUE WHERE (deleted_at IS NULL)
#  idx_unique_feature_per_contract                           (contract_id,entitlement_feature_id) UNIQUE WHERE ((contract_id IS NOT NULL) AND (deleted_at IS NULL))
#  idx_unique_feature_per_plan                               (entitlement_feature_id,plan_id) UNIQUE WHERE (deleted_at IS NULL)
#  idx_unique_feature_per_subscription                       (entitlement_feature_id,subscription_id) UNIQUE WHERE (deleted_at IS NULL)
#  index_entitlement_entitlements_on_catalog_plan_id         (catalog_plan_id)
#  index_entitlement_entitlements_on_entitlement_feature_id  (entitlement_feature_id)
#  index_entitlement_entitlements_on_organization_id         (organization_id)
#  index_entitlement_entitlements_on_plan_id                 (plan_id)
#  index_entitlement_entitlements_on_subscription_id         (subscription_id)
#
# Foreign Keys
#
#  fk_rails_...  (catalog_plan_id => catalog_plans.id)
#  fk_rails_...  (contract_id => contracts.id)
#  fk_rails_...  (entitlement_feature_id => entitlement_features.id)
#  fk_rails_...  (organization_id => organizations.id)
#  fk_rails_...  (plan_id => plans.id)
#  fk_rails_...  (subscription_id => subscriptions.id)
#
