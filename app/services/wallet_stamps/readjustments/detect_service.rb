# frozen_string_literal: true

module WalletStamps
  module Readjustments
    # Finds, in the split a refresh computed, the usage stamped with a wallet's code that wallets after
    # it pay for: under the key "<metric id>/<code>" the wallet itself covers its share and the
    # wallets after it cover the rest. A code no active wallet carries is not targeted (the allocator
    # treats the fee as untargeted) and never shows up here.
    class DetectService < BaseService
      # overflow: {key => {payer code => cents}}, per (subscription id, period start, metric id, code).
      Result = BaseResult[:items, :overflow]

      Item = Data.define(:subscription_id, :period_start, :billable_metric_id, :code, :share, :payers) do
        def overflow
          payers.sum { |_code, cents| cents }
        end

        def key
          [subscription_id, period_start, billable_metric_id, code]
        end
      end

      def self.for_customer(customer)
        wallets = customer.wallets.active.includes(:recurring_transaction_rules, :wallet_targets).in_application_order.reject(&:reserved_for_expiration_invoice?)

        call!(wallets:, amounts: wallets.index_with(&:ongoing_billable_metric_amounts))
      end

      # wallets: in application order. amounts: each wallet's split,
      # {subscription id => {period start => {"<metric id>/<code>" => cents}}}.
      def initialize(wallets:, amounts:)
        @wallets = wallets
        @amounts = amounts

        super
      end

      def call
        result.items = covered_keys.filter_map { |subscription_id, period_start, key| item(subscription_id, period_start, key) }
        result.overflow = result.items.to_h { [it.key, it.payers.to_h] }
        result
      end

      private

      attr_reader :wallets, :amounts

      def covered_keys
        amounts.values.flat_map do |by_subscription|
          by_subscription.flat_map do |subscription_id, by_period|
            by_period.flat_map { |period_start, by_key| by_key.keys.grep(%r{/}).map { [subscription_id, period_start, it] } }
          end
        end.uniq
      end

      def item(subscription_id, period_start, key)
        billable_metric_id, code = key.split("/", 2)
        index = wallets.index { it.code == code }
        return unless index

        coverage = ->(wallet) { amounts.dig(wallet, subscription_id, period_start, key).to_i }
        payers = wallets.drop(index + 1).filter_map { [it.code, coverage.call(it)] if it.code.present? && coverage.call(it).positive? }
        return if payers.empty?

        Item.new(subscription_id:, period_start:, billable_metric_id:, code:, share: coverage.call(wallets[index]), payers:)
      end
    end
  end
end
