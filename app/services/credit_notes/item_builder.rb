# frozen_string_literal: true

module CreditNotes
  # Estimates, previews and issued notes accept the same lines. Only issued notes
  # persist each item before validating the remaining balance of the next one.
  module ItemBuilder
    private

    def product_fee_feature_unavailable?
      return false if invoice.organization.feature_flag_enabled?(:product_catalog)
      return false unless items_attr.is_a?(Array)

      fee_ids = items_attr.filter_map { |item| item[:fee_id] if item.respond_to?(:key?) && item.key?(:fee_id) }
      invoice.fees.where(id: fee_ids).product.exists?
    end

    def build_items
      return result.validation_failure!(errors: {items: ["must_be_an_array"]}) unless items_attr.is_a?(Array)

      items_attr.each do |item_attr|
        amount = ItemAmount.parse(item_attr[:amount_cents])
        return result.single_validation_failure!(field: :amount_cents, error_code: "invalid_value") unless amount

        item = credit_note.items.new(
          organization_id: invoice.organization_id,
          fee: invoice.fees.find_by(id: item_attr[:fee_id]),
          amount_cents: amount.cents,
          precise_amount_cents: amount.precise_cents,
          amount_currency: invoice.currency
        )
        break unless valid_item?(item)

        item.save! if credit_note.persisted?
      end
    end

    def valid_item?(item)
      CreditNotes::ValidateItemService.new(result, item:).valid?
    end
  end
end
