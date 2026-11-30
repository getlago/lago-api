# frozen_string_literal: true

module IntegrationCollectionMappings
  class QuickbooksCollectionMapping < BaseCollectionMapping
    validate :validate_tax_code, if: :tax_code_check_needed?

    # Why the tax code of a `tax` mapping cannot be sent, read from the stored tax codes of its integration,
    # so a refresh that adds a rate to the code or removes it shows on mappings saved before.
    # The invoice tax amount is sent on its own, so the code must not add a rate on top of it.
    def tax_code_error
      return unless tax?

      tax_code = IntegrationItem.tax.find_by(integration_id:, external_id:)
      return "tax_code_not_found" if tax_code.nil?

      "tax_rate_must_be_zero" unless tax_code.tax_rate&.zero?
    end

    private

    # Runs on create (mapping_type changes from nil) and when external_id or mapping_type changes,
    # so legacy mappings that point at an item id can still be edited.
    def tax_code_check_needed?
      tax? && (
        will_save_change_to_mapping_type? ||
        attribute_in_database(:settings)&.dig("external_id") != external_id
      )
    end

    def validate_tax_code
      error = tax_code_error
      errors.add(:external_id, error) if error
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
