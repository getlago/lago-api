# frozen_string_literal: true

require "rails_helper"

describe "Targeted fees falling through to the next wallets", :premium, transaction: false do
  let(:feature_flags) { ["top_prio_wallet_stamping"] }
  let(:organization) do
    create(:organization, webhook_url: nil, premium_integrations: ["events_targeting_wallets"]).tap do |organization|
      organization.update_columns(feature_flags:) # rubocop:disable Rails/SkipsModelValidations
    end
  end
  let(:customer) { create(:customer, organization:) }
  let(:plan) { create(:plan, organization:, amount_cents: 0) }
  let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: "count_agg") }
  let(:jan15) { DateTime.new(2023, 1, 15) }

  let(:wallet_a) { create(:wallet, :with_inbound_transaction, customer:, code: "wallet_a", name: "A", balance_cents: 1000, credits_balance: 10.0, priority: 2) }
  let(:wallet_b) { create(:wallet, :with_inbound_transaction, customer:, code: "wallet_b", name: "B", balance_cents: 10_000, credits_balance: 100.0, priority: 1) }

  before do
    create(
      :standard_charge,
      :pay_in_advance,
      invoiceable: true,
      plan:,
      billable_metric:,
      accepts_target_wallet: true,
      properties: {amount: "1"}
    )

    travel_to(jan15) do
      wallet_a
      wallet_b
      create_subscription({external_customer_id: customer.external_id, external_id: "sub_pia", plan_code: plan.code})
    end
  end

  def send_targeted_events(count, day: 1)
    travel_to(jan15 + day.days) do
      count.times do
        create_event({
          code: billable_metric.code,
          transaction_id: SecureRandom.uuid,
          external_subscription_id: "sub_pia",
          properties: {target_wallet_code: "wallet_a"}
        })
      end
    end
  end

  context "with pay-in-advance fees targeted at a lower-priority wallet" do
    it "pays from the target until it is empty, then from the next wallet" do
      send_targeted_events(12)

      expect(customer.subscriptions.find_by(external_id: "sub_pia").fees.count).to eq(12)
      expect(wallet_a.reload.balance_cents).to eq(0)
      expect(wallet_b.reload.balance_cents).to eq(9800)
      expect(wallet_a.wallet_transactions.outbound.sum(:amount)).to eq(10)
      expect(wallet_b.wallet_transactions.outbound.sum(:amount)).to eq(2)
      expect(customer.invoices.sum(:total_amount_cents)).to eq(0)
    end
  end

  context "when the flag is switched off after having been on" do
    it "makes the target exclusive again" do
      send_targeted_events(5)
      expect(wallet_a.reload.balance_cents).to eq(500)

      organization.disable_feature_flag!(:top_prio_wallet_stamping)
      send_targeted_events(7, day: 2)

      expect(wallet_a.reload.balance_cents).to eq(0)
      expect(wallet_b.reload.balance_cents).to eq(10_000)
      expect(wallet_b.wallet_transactions.outbound).to be_empty
      expect(customer.invoices.sum(:total_amount_cents)).to eq(200)
    end
  end
end
