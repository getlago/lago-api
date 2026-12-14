# frozen_string_literal: true

module IntegrationMappings
  class FonoaMapping < BaseMapping
    validate :validate_tax_code, if: :tax_code_check_needed?

    private

    # Only on a change: a re-import can remove a code, and mappings saved before stay valid until edited.
    def tax_code_check_needed?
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
# Table name: integration_mappings
# Database name: primary
#
#  id                :uuid             not null, primary key
#  mappable_type     :string           not null
#  settings          :jsonb            not null
#  type              :string           not null
#  created_at        :datetime         not null
#  updated_at        :datetime         not null
#  billing_entity_id :uuid
#  integration_id    :uuid             not null
#  mappable_id       :uuid             not null
#  organization_id   :uuid             not null
#
# Indexes
#
#  index_integration_mappings_on_integration_id                     (integration_id)
#  index_integration_mappings_on_mappable                           (mappable_type,mappable_id)
#  index_integration_mappings_on_organization_id                    (organization_id)
#  index_integration_mappings_unique_billing_entity_id_is_not_null  (mappable_type,mappable_id,integration_id,billing_entity_id) UNIQUE WHERE (billing_entity_id IS NOT NULL)
#  index_integration_mappings_unique_billing_entity_id_is_null      (mappable_type,mappable_id,integration_id,organization_id) UNIQUE WHERE (billing_entity_id IS NULL)
#
# Foreign Keys
#
#  fk_rails_...  (billing_entity_id => billing_entities.id) ON DELETE => cascade
#  fk_rails_...  (integration_id => integrations.id)
#  fk_rails_...  (organization_id => organizations.id)
#
