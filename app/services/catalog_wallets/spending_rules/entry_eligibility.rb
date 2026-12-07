# frozen_string_literal: true

module CatalogWallets
  module SpendingRules
    module EntryEligibility
      def self.eligible?(entry, fee_input)
        covers?(entry.catalog_wallet, fee_input) &&
          entry.inbound? && entry.settled? &&
          settled_in_time?(entry, fee_input.window_ended_at)
      end

      def self.covers?(wallet, fee_input)
        fee = fee_input.fee

        fee.product? &&
          fee.contract_id == wallet.contract_id &&
          fee.amount_currency == wallet.currency &&
          SelectorMatcher.match?(wallet.selectors, fee) &&
          within_termination?(wallet.contract, fee_input.window_started_at)
      end

      def self.settled_in_time?(entry, window_ended_at)
        counted_from = (entry.allocation_type_billing_cycle? && entry.source_cycle_started_at) || entry.settled_at
        counted_from.present? && counted_from < window_ended_at
      end

      # As v1, which pays the invoice of a window the termination cuts short: the window only has to start before it.
      def self.within_termination?(contract, window_started_at)
        !contract.terminated? || window_started_at < contract.billing_ends_at
      end

      private_class_method :settled_in_time?, :within_termination?
    end
  end
end
