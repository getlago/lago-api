# frozen_string_literal: true

module CatalogWallets
  module SpendingRules
    module FeeOrder
      def self.sort(fee_inputs)
        fee_inputs.sort_by { |input| key(input) }
      end

      # Never keyed on fee id or created_at: a draft refresh recreates the fees,
      # and the open window's fees are never saved.
      def self.key(input)
        fee = input.fee

        [
          -input.ranking_amount,
          Time.zone.parse(fee.properties["from_datetime"].to_s),
          fee.contract_rate_card.rate_card.code,
          grouped_by_text(fee),
          true_up?(fee) ? 1 : 0,
          fee.contract_id.to_s,
          fee.pay_in_advance_event_transaction_id.to_s
        ]
      end

      def self.grouped_by_text(fee)
        fee.grouped_by.to_h.sort_by { |name, _| name.to_s }.to_h.to_json
      end

      def self.true_up?(fee)
        fee.true_up_parent_fee_id.present? || fee.true_up_parent_fee.present?
      end

      private_class_method :key, :grouped_by_text, :true_up?
    end
  end
end
