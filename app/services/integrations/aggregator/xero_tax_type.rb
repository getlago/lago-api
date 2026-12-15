# frozen_string_literal: true

module Integrations
  module Aggregator
    # A Xero line has a single TaxType and falls back to its account code default without one.
    # The TaxType is sent only when one mapped tax covers every billed fee of the document.
    module XeroTaxType
      private

      def with_tax_type(line)
        line["tax_type"] = tax_type if tax_type
        line
      end

      def tax_type
        return @tax_type if defined?(@tax_type)

        @tax_type = mapped_tax_type(single_tax_id)
      end

      def single_tax_id
        tax_ids = taxed_fees.map { |fee| fee.applied_taxes.map(&:tax_id) }.uniq

        tax_ids.first.first if tax_ids.one? && tax_ids.first.one?
      end

      def mapped_tax_type(tax_id)
        return unless tax_id

        mappings = integration.integration_mappings.select { |mapping| mapping.mappable_type == "Tax" && mapping.mappable_id == tax_id }
        mapping = mappings.find { |m| m.billing_entity_id == billing_entity.id } || mappings.find { |m| m.billing_entity_id.nil? }

        mapping&.external_id.presence
      end
    end
  end
end
