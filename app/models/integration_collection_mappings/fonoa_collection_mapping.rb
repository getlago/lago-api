# frozen_string_literal: true

module IntegrationCollectionMappings
  class FonoaCollectionMapping < BaseCollectionMapping
    # The other mapping types hold accounts or currencies, not a tax code.
    TAX_CODE_MAPPING_TYPES = %w[fallback_item coupon subscription_fee minimum_commitment tax prepaid_credit credit_note].freeze

    validate :validate_tax_code, if: :tax_code_check_needed?

    private

    # Only on a change: a re-import can remove a code, and mappings saved before stay valid until edited.
    def tax_code_check_needed?
      return false unless TAX_CODE_MAPPING_TYPES.include?(mapping_type)

      new_record? || attribute_in_database(:settings)&.dig("external_id") != external_id
    end

    def validate_tax_code
      return if IntegrationItem.tax.exists?(integration_id:, external_id:)

      errors.add(:external_id, "value_is_invalid")
    end
  end
end

# == Schema Information
#
# Table name: integration_collection_mappings
# Database name: primary
#
#  id                :uuid             not null, primary key
#  mapping_type      :integer          not null
#  settings          :jsonb            not null
#  type              :string           not null
#  created_at        :datetime         not null
#  updated_at        :datetime         not null
#  billing_entity_id :uuid
#  integration_id    :uuid             not null
#  organization_id   :uuid             not null
#
# Indexes
#
#  index_int_collection_mappings_unique_billing_entity_is_not_null  (mapping_type,integration_id,billing_entity_id) UNIQUE WHERE (billing_entity_id IS NOT NULL)
#  index_int_collection_mappings_unique_billing_entity_is_null      (mapping_type,integration_id,organization_id) UNIQUE WHERE (billing_entity_id IS NULL)
#  index_integration_collection_mappings_on_billing_entity_id       (billing_entity_id)
#  index_integration_collection_mappings_on_integration_id          (integration_id)
#  index_integration_collection_mappings_on_organization_id         (organization_id)
#
# Foreign Keys
#
#  fk_rails_...  (billing_entity_id => billing_entities.id) ON DELETE => cascade
#  fk_rails_...  (integration_id => integrations.id)
#  fk_rails_...  (organization_id => organizations.id)
#
