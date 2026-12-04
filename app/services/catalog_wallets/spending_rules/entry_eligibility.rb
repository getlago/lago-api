# frozen_string_literal: true

module CatalogWallets
  module SpendingRules
    module EntryEligibility
      def self.eligible?(entry, fee_input)
        wallet = entry.catalog_wallet
        fee = fee_input.fee

        fee.product? &&
          fee.contract_id == wallet.contract_id &&
          fee.amount_currency == wallet.currency &&
          entry.inbound? && entry.settled? &&
          SelectorMatcher.match?(wallet.selectors, fee) &&
          settled_in_time?(entry, fee_input.window_ended_at) &&
          within_termination?(wallet.contract, fee_input.window_ended_at)
      end

      def self.settled_in_time?(entry, window_ended_at)
        counted_from = (entry.allocation_type_billing_cycle? && entry.source_cycle_started_at) || entry.settled_at
        counted_from.present? && counted_from < window_ended_at
      end

      def self.within_termination?(contract, window_ended_at)
        !contract.terminated? || window_ended_at <= contract.billing_ends_at
      end

      private_class_method :settled_in_time?, :within_termination?
    end
  end
end
