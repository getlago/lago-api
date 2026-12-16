# frozen_string_literal: true

require "rails_helper"

# The events processor picks the wallet of an event with its own SQL, which repeats the order, the limits and the
# balance check that billing and the ongoing balance apply in Ruby. This spec runs a copy of that SQL next to them.
RSpec.describe Wallet do
  describe "events processor query" do
    let(:go_query) do
      <<~SQL.squish
        SELECT wallets.code
        FROM wallets
        WHERE wallets.customer_id = ?
          AND wallets.status = 0
          AND wallets.code <> ''
          AND (wallets.expiration_at IS NULL OR wallets.expiration_at > ?)
          AND wallets.balance_cents > 0
          AND wallets.ongoing_balance_cents > 0
          AND (
            'charge' = ANY(wallets.allowed_fee_types)
            OR EXISTS (SELECT 1 FROM wallet_targets WHERE wallet_targets.wallet_id = wallets.id AND wallet_targets.billable_metric_id = ?)
            OR (
              cardinality(wallets.allowed_fee_types) = 0
              AND NOT EXISTS (SELECT 1 FROM wallet_targets WHERE wallet_targets.wallet_id = wallets.id)
            )
          )
        ORDER BY wallets.priority, wallets.expiration_at ASC NULLS LAST, wallets.created_at
        LIMIT 1
      SQL
    end
    let(:out_of_sync) do
      "The wallet rule changed. Make the same change in topWalletCodeQuery (events-processor/models/wallets.go in " \
        "getlago/lago), then copy the new query here."
    end

    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:) }
    let(:subscription) { create(:subscription, customer:, organization:) }
    let(:metric) { create(:billable_metric, organization:) }
    let(:other_metric) { create(:billable_metric, organization:) }
    let(:charge) { create(:standard_charge, organization:, plan: subscription.plan, billable_metric: metric) }
    let(:invoice) { create(:invoice, customer:, organization:, currency: "EUR", taxes_amount_cents: 0, total_amount_cents: 100) }
    let(:fee) do
      create(:charge_fee, invoice:, subscription:, organization:, charge:,
        amount_cents: 100, precise_amount_cents: 100, taxes_amount_cents: 0, taxes_precise_amount_cents: 0)
    end

    def create_wallet(code, metrics: [], **attributes)
      wallet = create(:wallet, customer:, organization:, code:, balance_cents: 1000, ongoing_balance_cents: 1000, **attributes)
      metrics.each { |billable_metric| create(:wallet_target, wallet:, billable_metric:) }
    end

    def picked_by_events_processor
      sql = described_class.sanitize_sql_array([go_query, customer.id, Time.current, metric.id])
      described_class.connection.select_value(sql)
    end

    def picked_by_billing
      Credits::AllocatePrepaidCreditsByWalletsService.call!(invoice:).wallet_transactions.keys.first&.code
    end

    def picked_by_ongoing_balance
      allocations = Wallets::Balance::AllocateOngoingUsageByWalletsService.call!(
        customer:,
        wallets: customer.wallets.active.in_application_order.includes(:wallet_targets, :recurring_transaction_rules).to_a,
        current_usage_fees: [fee],
        draft_invoices_fees: [],
        progressive_billing_fees: [],
        pay_in_advance_fees: []
      ).wallet_allocations

      allocations.find { |_wallet, amount| amount.positive? }&.first&.code
    end

    def expect_same_wallet(code)
      expect(picked_by_billing).to eq(code), "Billing uses #{picked_by_billing.inspect}, the query #{code.inspect}. #{out_of_sync}"
      expect(picked_by_ongoing_balance).to eq(code),
        "The ongoing balance uses #{picked_by_ongoing_balance.inspect}, the query #{code.inspect}. #{out_of_sync}"
    end

    context "with wallets of every order and limit" do
      before do
        fee
        # Created from the last to the first, so the creation order alone gives another result.
        create_wallet("newer", priority: 7, created_at: 1.day.ago)
        create_wallet("older", priority: 7, created_at: 2.days.ago)
        create_wallet("expires_later", priority: 7, expiration_at: 2.days.from_now)
        create_wallet("expires_first", priority: 7, expiration_at: 1.day.from_now)
        create_wallet("charges_and_other_metric", priority: 6, allowed_fee_types: %w[charge], metrics: [other_metric])
        create_wallet("charges", priority: 5, allowed_fee_types: %w[subscription charge])
        create_wallet("subscriptions_and_metric", priority: 4, allowed_fee_types: %w[subscription], metrics: [metric])
        create_wallet("metric", priority: 3, metrics: [other_metric, metric])
        create_wallet("subscriptions", priority: 2, allowed_fee_types: %w[subscription])
        create_wallet("other_metric", priority: 1, metrics: [other_metric])
      end

      it "is the wallet that billing and the ongoing balance use first, until none can pay" do
        picked = []
        loop do
          code = picked_by_events_processor
          expect_same_wallet(code)
          break if code.nil?

          picked << code
          customer.wallets.find_by!(code:).update!(status: :terminated)
        end

        expect(picked).to eq(%w[
          metric subscriptions_and_metric charges charges_and_other_metric expires_first expires_later older newer
        ])
      end
    end

    context "when the first wallet has no balance left" do
      before do
        fee
        create_wallet("empty", priority: 1, balance_cents: 0)
        create_wallet("one_cent", priority: 2, balance_cents: 1)
      end

      it "is the next wallet, even with one cent" do
        expect(picked_by_events_processor).to eq("one_cent")
        expect_same_wallet("one_cent")
      end
    end

    it "knows every column of the wallet targets" do
      expect(WalletTarget.column_names).to match_array(%w[id organization_id wallet_id billable_metric_id created_at updated_at]), out_of_sync
    end
  end
end
