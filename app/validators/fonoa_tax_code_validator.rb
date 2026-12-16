# frozen_string_literal: true

# Checks that a Fonoa mapping points to a tax code imported for its integration.
class FonoaTaxCodeValidator < ActiveModel::EachValidator
  def validate_each(record, attribute, value)
    return if IntegrationItem.tax.exists?(integration_id: record.integration_id, external_id: value)

    record.errors.add(attribute, "value_is_invalid")
  end
end
