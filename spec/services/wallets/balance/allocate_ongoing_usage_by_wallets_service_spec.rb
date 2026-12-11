# frozen_string_literal: true

require "rails_helper"

RSpec.describe Wallets::Balance::AllocateOngoingUsageByWalletsService do
  subject(:result) do
    described_class.call(
      customer:,
      wallets:,
      current_usage_fees:,
      draft_invoices_fees:,
      progressive_billing_fees:,
      pay_in_advance_fees:,
      with_billable_metric_amounts:
    )
  end

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:customer) { create_default(:customer, organization:) }

  before_all do
    create_default(:plan)
  end

  let(:subscription) { create(:subscription, customer:, organization:) }
  let(:invoice) { create(:invoice, customer:, organization:) }

  let(:draft_invoices_fees) { [] }
  let(:progressive_billing_fees) { [] }
  let(:pay_in_advance_fees) { [] }
  let(:with_billable_metric_amounts) { false }

  # Wallet B (free, consumed first) and Wallet A (paid), as in the ticket worked example.
  let(:wallet_b) { create(:wallet, customer:, organization:, balance_cents: 50, priority: 1) }
  let(:wallet_a) { create(:wallet, customer:, organization:, balance_cents: 150, priority: 2) }
  let(:wallets) { [wallet_b, wallet_a] }

  def usage_fee(amount_cents:, charge: create(:standard_charge, organization:), currency: "EUR")
    create(:charge_fee, charge:, subscription:, organization:, invoice:,
      amount_cents:, taxes_amount_cents: 0, amount_currency: currency)
  end

  describe "#call" do
    describe "billable metric amounts" do
      let(:with_billable_metric_amounts) { true }
      let(:charge) { create(:standard_charge, organization:) }
      let(:billable_metric_id) { charge.billable_metric_id }
      # The billing period of the factory's charge fees.
      let(:period) { "2022-08-01T00:00:00Z" }

      context "without being asked for them" do
        let(:with_billable_metric_amounts) { false }
        let(:current_usage_fees) { [usage_fee(amount_cents: 80, charge:)] }

        it "computes none, leaving the allocation as it was" do
          expect(result.billable_metric_amounts).to eq({})
          expect(result.wallet_allocations).to eq({wallet_b => 50, wallet_a => 30})
        end
      end

      context "when usage overflows the first wallet" do
        let(:current_usage_fees) { [usage_fee(amount_cents: 80, charge:)] }

        it "records each wallet's part of the billable metric" do
          expect(result.billable_metric_amounts).to eq({
            wallet_b => {subscription.id => {period => {billable_metric_id => 50}}},
            wallet_a => {subscription.id => {period => {billable_metric_id => 30}}}
          })
        end
      end

      context "when usage exceeds every wallet's balance" do
        let(:current_usage_fees) { [usage_fee(amount_cents: 300, charge:)] }

        it "records no more than each balance, as billing would take, while the ongoing balance goes negative" do
          expect(result.wallet_allocations).to eq({wallet_b => 50, wallet_a => 250})
          expect(result.billable_metric_amounts).to eq({
            wallet_b => {subscription.id => {period => {billable_metric_id => 50}}},
            wallet_a => {subscription.id => {period => {billable_metric_id => 150}}}
          })
        end
      end

      context "when the first wallet has an active threshold-based recurring rule" do
        let(:current_usage_fees) { [usage_fee(amount_cents: 80, charge:)] }

        before { create(:recurring_transaction_rule, wallet: wallet_b, organization:, trigger: :threshold) }

        it "records what billing would take, which cascades past the threshold wallet" do
          expect(result.wallet_allocations).to eq({wallet_b => 80, wallet_a => 0})
          expect(result.billable_metric_amounts).to eq({
            wallet_b => {subscription.id => {period => {billable_metric_id => 50}}},
            wallet_a => {subscription.id => {period => {billable_metric_id => 30}}}
          })
        end
      end

      context "when the usage is taxed" do
        let(:current_usage_fees) do
          [create(:charge_fee, charge:, subscription:, organization:, invoice:, amount_cents: 100,
            taxes_amount_cents: 20, amount_currency: "EUR")]
        end

        it "records each wallet's part of the usage without its tax" do
          expect(result.wallet_allocations).to eq({wallet_b => 50, wallet_a => 70})
          expect(result.billable_metric_amounts).to eq({
            wallet_b => {subscription.id => {period => {billable_metric_id => 42}}},
            wallet_a => {subscription.id => {period => {billable_metric_id => 58}}}
          })
        end
      end

      context "when a wallet absorbs nothing" do
        let(:current_usage_fees) { [usage_fee(amount_cents: 30, charge:)] }

        it "records an empty breakdown, so a refresh clears what it held before" do
          expect(result.billable_metric_amounts).to eq({wallet_b => {subscription.id => {period => {billable_metric_id => 30}}}, wallet_a => {}})
        end
      end

      context "with a subscription fee on a draft invoice" do
        let(:current_usage_fees) { [usage_fee(amount_cents: 30, charge:)] }
        let(:draft_invoices_fees) do
          [create(:fee, subscription:, organization:, invoice:, amount_cents: 40, taxes_amount_cents: 0, amount_currency: "EUR")]
        end

        it "records only charge usage, while the subscription fee still takes its share of the balance" do
          expect(result.wallet_allocations).to eq({wallet_b => 50, wallet_a => 20})
          expect(result.billable_metric_amounts).to eq({
            wallet_b => {subscription.id => {period => {billable_metric_id => 10}}},
            wallet_a => {subscription.id => {period => {billable_metric_id => 20}}}
          })
        end
      end

      context "when a coupon leaves a fraction of a cent" do
        let(:current_usage_fees) { [] }
        let(:draft_invoices_fees) do
          [create(:charge_fee, charge:, subscription:, organization:, invoice:, amount_cents: 30,
            taxes_amount_cents: 0, precise_coupons_amount_cents: 0.4, amount_currency: "EUR")]
        end

        it "records whole cents" do
          expect(result.billable_metric_amounts).to eq({wallet_b => {subscription.id => {period => {billable_metric_id => 30}}}, wallet_a => {}})
        end
      end

      context "when several billable metrics each carry half a cent" do
        let(:other_charge) { create(:standard_charge, organization:) }
        let(:current_usage_fees) { [] }
        let(:draft_invoices_fees) do
          [
            create(:charge_fee, charge:, subscription:, organization:, invoice:, amount_cents: 21,
              taxes_amount_cents: 0, precise_coupons_amount_cents: 0.5, amount_currency: "EUR"),
            create(:charge_fee, charge: other_charge, subscription:, organization:, invoice:, amount_cents: 11,
              taxes_amount_cents: 0, precise_coupons_amount_cents: 0.5, amount_currency: "EUR")
          ]
        end

        it "never records more than the wallet covers" do
          expect(result.billable_metric_amounts).to eq({
            wallet_b => {subscription.id => {period => {billable_metric_id => 21, other_charge.billable_metric_id => 10}}},
            wallet_a => {}
          })
        end
      end

      context "when another billable metric of the period is over-billed" do
        let(:other_charge) { create(:standard_charge, organization:) }
        let(:current_usage_fees) { [usage_fee(amount_cents: 100, charge:), usage_fee(amount_cents: 50, charge: other_charge)] }
        let(:progressive_billing_fees) { [usage_fee(amount_cents: 300, charge: other_charge)] }

        it "still covers the others in full, since billing gives the excess back instead of taking it from them" do
          expect(result.billable_metric_amounts).to eq({
            wallet_b => {subscription.id => {period => {billable_metric_id => 50}}},
            wallet_a => {subscription.id => {period => {billable_metric_id => 50}}}
          })
        end
      end

      context "when two subscriptions share the billable metric" do
        let(:other_subscription) { create(:subscription, customer:, organization:) }
        let(:current_usage_fees) do
          [
            usage_fee(amount_cents: 60, charge:),
            create(:charge_fee, charge:, subscription: other_subscription, organization:, invoice:, amount_cents: 30,
              taxes_amount_cents: 0, amount_currency: "EUR")
          ]
        end

        it "splits what each wallet covers between them by their usage, keeping the cents" do
          expect(result.billable_metric_amounts).to eq({
            wallet_b => {subscription.id => {period => {billable_metric_id => 33}}, other_subscription.id => {period => {billable_metric_id => 17}}},
            wallet_a => {subscription.id => {period => {billable_metric_id => 27}}, other_subscription.id => {period => {billable_metric_id => 13}}}
          })
        end
      end

      context "when subscriptions in two currencies share the billable metric" do
        let(:usd_subscription) { create(:subscription, customer:, organization:) }
        let(:usd_wallet) { create(:wallet, customer:, organization:, currency: "USD", balance_cents: 500, priority: 3) }
        let(:wallets) { [wallet_b, wallet_a, usd_wallet] }
        let(:current_usage_fees) do
          [
            usage_fee(amount_cents: 80, charge:),
            create(:charge_fee, charge:, subscription: usd_subscription, organization:, invoice:, amount_cents: 70,
              taxes_amount_cents: 0, amount_currency: "USD")
          ]
        end

        it "records each subscription only on wallets of its currency" do
          expect(result.billable_metric_amounts).to eq({
            wallet_b => {subscription.id => {period => {billable_metric_id => 50}}},
            wallet_a => {subscription.id => {period => {billable_metric_id => 30}}},
            usd_wallet => {usd_subscription.id => {period => {billable_metric_id => 70}}}
          })
        end
      end

      context "when subscriptions sharing the billable metric are taxed differently" do
        let(:wallets) { [wallet_a] }
        let(:other_subscription) { create(:subscription, customer:, organization:) }
        let(:current_usage_fees) do
          [
            usage_fee(amount_cents: 100, charge:),
            create(:charge_fee, charge:, subscription: other_subscription, organization:, invoice:, amount_cents: 100,
              taxes_amount_cents: 100, amount_currency: "EUR")
          ]
        end

        it "removes each subscription's own tax" do
          expect(result.billable_metric_amounts).to eq({
            wallet_a => {subscription.id => {period => {billable_metric_id => 50}}, other_subscription.id => {period => {billable_metric_id => 50}}}
          })
        end
      end

      context "when last period's draft invoice is still in its grace period" do
        let(:wallet_b) { create(:wallet, customer:, organization:, balance_cents: 100, priority: 1) }
        let(:wallet_a) { create(:wallet, customer:, organization:, balance_cents: 1000, priority: 2) }
        let(:draft_invoices_fees) do
          [create(:charge_fee, charge:, subscription:, organization:, invoice:, amount_cents: 100, taxes_amount_cents: 0,
            amount_currency: "EUR", properties: {"charges_from_datetime" => "2026-09-01T00:00:00Z", "charges_to_datetime" => "2026-09-30T23:59:59Z"})]
        end
        let(:current_usage_fees) do
          [create(:charge_fee, charge:, subscription:, organization:, invoice:, amount_cents: 50, taxes_amount_cents: 0,
            amount_currency: "EUR", properties: {"charges_from_datetime" => "2026-10-01T00:00:00Z", "charges_to_datetime" => "2026-10-31T23:59:59Z"})]
        end

        it "covers the draft first, as billing will, and keeps each period apart" do
          expect(result.billable_metric_amounts).to eq({
            wallet_b => {subscription.id => {"2026-09-01T00:00:00Z" => {billable_metric_id => 100}}},
            wallet_a => {subscription.id => {"2026-10-01T00:00:00Z" => {billable_metric_id => 50}}}
          })
        end
      end

      context "when last period's draft and this period's usage are on different metrics" do
        let(:other_charge) { create(:standard_charge, organization:) }
        let(:wallet_b) { create(:wallet, customer:, organization:, balance_cents: 100, priority: 1) }
        let(:wallet_a) { create(:wallet, customer:, organization:, balance_cents: 1000, priority: 2) }
        let(:draft_invoices_fees) do
          [create(:charge_fee, charge: other_charge, subscription:, organization:, invoice:, amount_cents: 80, taxes_amount_cents: 0,
            amount_currency: "EUR", properties: {"charges_from_datetime" => "2026-09-01T00:00:00Z", "charges_to_datetime" => "2026-09-30T23:59:59Z"})]
        end
        let(:current_usage_fees) do
          [create(:charge_fee, charge:, subscription:, organization:, invoice:, amount_cents: 120, taxes_amount_cents: 0,
            amount_currency: "EUR", properties: {"charges_from_datetime" => "2026-10-01T00:00:00Z", "charges_to_datetime" => "2026-10-31T23:59:59Z"})]
        end

        it "still covers the draft first, although this period's metric is larger" do
          expect(result.billable_metric_amounts).to eq({
            wallet_b => {subscription.id => {
              "2026-09-01T00:00:00Z" => {other_charge.billable_metric_id => 80},
              "2026-10-01T00:00:00Z" => {billable_metric_id => 20}
            }},
            wallet_a => {subscription.id => {"2026-10-01T00:00:00Z" => {billable_metric_id => 100}}}
          })
        end
      end

      context "when this period is over-billed while last period's draft is pending" do
        let(:other_charge) { create(:standard_charge, organization:) }
        let(:wallets) { [wallet_a] }
        let(:wallet_a) { create(:wallet, customer:, organization:, balance_cents: 1000, priority: 2) }
        let(:draft_invoices_fees) do
          [create(:charge_fee, charge:, subscription:, organization:, invoice:, amount_cents: 100, taxes_amount_cents: 0,
            amount_currency: "EUR", properties: {"charges_from_datetime" => "2026-09-01T00:00:00Z", "charges_to_datetime" => "2026-09-30T23:59:59Z"})]
        end
        let(:current_usage_fees) do
          [create(:charge_fee, charge: other_charge, subscription:, organization:, invoice:, amount_cents: 10, taxes_amount_cents: 0,
            amount_currency: "EUR", properties: {"charges_from_datetime" => "2026-10-01T00:00:00Z", "charges_to_datetime" => "2026-10-31T23:59:59Z"})]
        end
        let(:progressive_billing_fees) do
          [create(:charge_fee, charge: other_charge, subscription:, organization:, invoice:, amount_cents: 60, taxes_amount_cents: 0,
            amount_currency: "EUR", properties: {"charges_from_datetime" => "2026-10-01T00:00:00Z", "charges_to_datetime" => "2026-10-31T23:59:59Z"})]
        end

        it "still covers the draft in full, since it lands on its own invoice" do
          expect(result.billable_metric_amounts).to eq({
            wallet_a => {subscription.id => {"2026-09-01T00:00:00Z" => {billable_metric_id => 100}}}
          })
        end
      end

      context "when subscriptions on different intervals are billed at different dates" do
        let(:wallet_a) { create(:wallet, customer:, organization:, balance_cents: 100, priority: 2) }
        let(:wallets) { [wallet_a] }
        let(:yearly_subscription) { create(:subscription, customer:, organization:) }
        let(:other_charge) { create(:standard_charge, organization:) }
        let(:current_usage_fees) do
          [
            create(:charge_fee, charge: other_charge, subscription: yearly_subscription, organization:, invoice:, amount_cents: 500, taxes_amount_cents: 0,
              amount_currency: "EUR", properties: {"charges_from_datetime" => "2026-01-01T00:00:00Z", "charges_to_datetime" => "2026-12-31T23:59:59Z"}),
            create(:charge_fee, charge:, subscription:, organization:, invoice:, amount_cents: 30, taxes_amount_cents: 0,
              amount_currency: "EUR", properties: {"charges_from_datetime" => "2026-10-01T00:00:00Z", "charges_to_datetime" => "2026-10-31T23:59:59Z"})
          ]
        end

        it "covers first the period billed first, although the other one started earlier" do
          expect(result.billable_metric_amounts).to eq({
            wallet_a => {
              subscription.id => {"2026-10-01T00:00:00Z" => {billable_metric_id => 30}},
              yearly_subscription.id => {"2026-01-01T00:00:00Z" => {other_charge.billable_metric_id => 70}}
            }
          })
        end
      end

      context "when subscriptions billed on the same invoice started at different dates" do
        let(:wallet_a) { create(:wallet, customer:, organization:, balance_cents: 100, priority: 2) }
        let(:wallets) { [wallet_a] }
        let(:other_subscription) { create(:subscription, customer:, organization:) }
        let(:current_usage_fees) do
          [
            create(:charge_fee, charge:, subscription:, organization:, invoice:, amount_cents: 100, taxes_amount_cents: 0,
              amount_currency: "EUR", properties: {"charges_from_datetime" => "2026-10-01T00:00:00Z", "charges_to_datetime" => "2026-10-31T23:59:59Z"}),
            create(:charge_fee, charge:, subscription: other_subscription, organization:, invoice:, amount_cents: 100, taxes_amount_cents: 0,
              amount_currency: "EUR", properties: {"charges_from_datetime" => "2026-10-15T10:00:00Z", "charges_to_datetime" => "2026-10-31T23:59:59Z"})
          ]
        end

        it "shares the wallet between them as their invoice will, each under its own period start" do
          expect(result.billable_metric_amounts).to eq({
            wallet_a => {
              subscription.id => {"2026-10-01T00:00:00Z" => {billable_metric_id => 50}},
              other_subscription.id => {"2026-10-15T10:00:00Z" => {billable_metric_id => 50}}
            }
          })
        end
      end

      context "when the fee targets a wallet" do
        around { |test| lago_premium! { test.run } }

        let(:organization) { create(:organization, premium_integrations: ["events_targeting_wallets"]) }
        let(:customer) { create(:customer, organization:) }
        let(:charge) { create(:standard_charge, organization:, accepts_target_wallet: true) }
        let(:wallet_a) { create(:wallet, customer:, organization:, code: "wallet-a", balance_cents: 150, priority: 2) }
        let(:current_usage_fees) do
          [create(:charge_fee, charge:, subscription:, organization:, invoice:, amount_cents: 80,
            taxes_amount_cents: 0, amount_currency: "EUR", grouped_by: {"target_wallet_code" => "wallet-a"})]
        end

        it "records it on the targeted wallet, ahead of priority, apart from untargeted usage" do
          expect(result.billable_metric_amounts).to eq({wallet_b => {}, wallet_a => {subscription.id => {period => {"#{billable_metric_id}/wallet-a" => 80}}}})
        end
      end

      context "when the targeted wallet also covers untargeted usage of the metric" do
        around { |test| lago_premium! { test.run } }

        let(:organization) { create(:organization, premium_integrations: ["events_targeting_wallets"]) }
        let(:customer) { create(:customer, organization:) }
        let(:charge) { create(:standard_charge, organization:, accepts_target_wallet: true) }
        let(:wallet_a) { create(:wallet, customer:, organization:, code: "wallet-a", balance_cents: 150, priority: 2) }
        let(:wallets) { [wallet_a] }
        let(:current_usage_fees) do
          [
            create(:charge_fee, charge:, subscription:, organization:, invoice:, amount_cents: 80,
              taxes_amount_cents: 0, amount_currency: "EUR", grouped_by: {"target_wallet_code" => "wallet-a"}),
            usage_fee(amount_cents: 30, charge:)
          ]
        end

        it "records the two apart, so each can be attributed to its own usage" do
          expect(result.billable_metric_amounts).to eq({
            wallet_a => {subscription.id => {period => {"#{billable_metric_id}/wallet-a" => 80, billable_metric_id => 30}}}
          })
        end
      end
    end

    context "with a single fee that overflows the first wallet" do
      let(:current_usage_fees) { [usage_fee(amount_cents: 80)] }

      it "cascades the overflow onto the next wallet in priority order" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({wallet_b => 50, wallet_a => 30})
      end
    end

    context "when the first wallet has an active threshold-based recurring rule" do
      let(:current_usage_fees) { [usage_fee(amount_cents: 80)] }

      before { create(:recurring_transaction_rule, wallet: wallet_b, organization:, trigger: :threshold) }

      it "absorbs everything on the threshold wallet and does not cascade" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({wallet_b => 80, wallet_a => 0})
      end
    end

    context "when both wallets have an active threshold-based recurring rule" do
      let(:current_usage_fees) { [usage_fee(amount_cents: 80)] }

      before do
        create(:recurring_transaction_rule, wallet: wallet_b, organization:, trigger: :threshold)
        create(:recurring_transaction_rule, wallet: wallet_a, organization:, trigger: :threshold)
      end

      it "lets the highest-priority threshold wallet absorb everything and does not cascade" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({wallet_b => 80, wallet_a => 0})
      end
    end

    context "when the threshold rule is not active" do
      let(:current_usage_fees) { [usage_fee(amount_cents: 80)] }

      before { create(:recurring_transaction_rule, wallet: wallet_b, organization:, trigger: :threshold, status: :terminated) }

      it "cascades as if there were no threshold rule" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({wallet_b => 50, wallet_a => 30})
      end
    end

    context "when a wallet has an active non-threshold (interval) recurring rule" do
      let(:current_usage_fees) { [usage_fee(amount_cents: 80)] }

      before { create(:recurring_transaction_rule, wallet: wallet_b, organization:, trigger: :interval) }

      it "cascades like a normal wallet instead of absorbing everything" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({wallet_b => 50, wallet_a => 30})
      end
    end

    context "when a middle-priority wallet has an active threshold-based recurring rule" do
      let(:w1) { create(:wallet, customer:, organization:, balance_cents: 50, priority: 1) }
      let(:w2) { create(:wallet, customer:, organization:, balance_cents: 50, priority: 2) }
      let(:w3) { create(:wallet, customer:, organization:, balance_cents: 50, priority: 3) }
      let(:wallets) { [w1, w2, w3] }
      let(:current_usage_fees) { [usage_fee(amount_cents: 200)] }

      before { create(:recurring_transaction_rule, wallet: w2, organization:, trigger: :threshold) }

      it "fills the higher-priority wallet, then the threshold wallet absorbs the rest and stops the cascade" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({w1 => 50, w2 => 150, w3 => 0})
      end
    end

    context "with a single wallet" do
      let(:wallets) { [wallet_a] }
      let(:current_usage_fees) { [usage_fee(amount_cents: 80)] }

      it "allocates the full usage to that wallet" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({wallet_a => 80})
      end
    end

    context "with a single non-threshold wallet whose usage exceeds its balance" do
      let(:wallets) { [wallet_b] }
      let(:current_usage_fees) { [usage_fee(amount_cents: 80)] }

      it "lets the lone wallet absorb the overflow and go negative" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({wallet_b => 80})
      end
    end

    context "when usage exceeds the sum of all wallet balances and no threshold rule exists" do
      let(:current_usage_fees) { [usage_fee(amount_cents: 250)] }

      it "fills each wallet then lets the last one absorb the overflow and go negative" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({wallet_b => 50, wallet_a => 200})
      end
    end

    context "with a pay-in-advance offset reducing the net usage" do
      let(:charge) { create(:standard_charge, organization:, pay_in_advance: true) }
      let(:usage) { usage_fee(amount_cents: 80, charge:) }
      let(:billed) { usage_fee(amount_cents: 30, charge:) }
      let(:current_usage_fees) { [usage] }
      let(:pay_in_advance_fees) { [billed] }

      it "nets the already-billed amount before cascading" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({wallet_b => 50, wallet_a => 0})
      end
    end

    context "with a progressive-billing offset reducing the net usage" do
      let(:charge) { create(:standard_charge, organization:) }
      let(:usage) { usage_fee(amount_cents: 80, charge:) }
      # Already progressively billed for the same charge, so it nets against the usage key.
      let(:billed) do
        create(:charge_fee, charge:, subscription:, organization:, invoice:,
          amount_cents: 30, taxes_amount_cents: 0, precise_coupons_amount_cents: 0, amount_currency: "EUR")
      end
      let(:current_usage_fees) { [usage] }
      let(:progressive_billing_fees) { [billed] }

      it "nets the progressively-billed amount before cascading" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({wallet_b => 50, wallet_a => 0})
      end
    end

    context "with a draft invoice fee adding to the net usage" do
      let(:charge) { create(:standard_charge, organization:) }
      let(:current_usage_fees) { [usage_fee(amount_cents: 40, charge:)] }
      let(:draft_invoices_fees) { [usage_fee(amount_cents: 40, charge:)] }

      it "sums usage and draft amounts before cascading" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({wallet_b => 50, wallet_a => 30})
      end
    end

    context "with wallet billable-metric targeting" do
      let(:billable_metric1) { create(:billable_metric, organization:) }
      let(:billable_metric2) { create(:billable_metric, organization:) }
      let(:charge1) { create(:standard_charge, organization:, billable_metric: billable_metric1) }
      let(:charge2) { create(:standard_charge, organization:, billable_metric: billable_metric2) }

      let(:wallet_b) { create(:wallet, customer:, organization:, balance_cents: 1000, priority: 1) }
      let(:wallet_a) { create(:wallet, customer:, organization:, balance_cents: 2000, priority: 2) }

      let(:current_usage_fees) { [usage_fee(amount_cents: 600, charge: charge1), usage_fee(amount_cents: 500, charge: charge2)] }

      before { create(:wallet_target, wallet: wallet_b, billable_metric: billable_metric1, organization:) }

      it "routes targeted fees to the targeting wallet and the rest to the unrestricted wallet" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({wallet_b => 600, wallet_a => 500})
      end
    end

    context "with wallet fee-type restriction (allowed_fee_types)" do
      # wallet_b only accepts subscription fees, so the charge usage cascades past it to wallet_a.
      let(:wallet_b) { create(:wallet, customer:, organization:, balance_cents: 1000, priority: 1, allowed_fee_types: %w[subscription]) }
      let(:wallet_a) { create(:wallet, customer:, organization:, balance_cents: 2000, priority: 2, allowed_fee_types: %w[charge]) }
      let(:current_usage_fees) { [usage_fee(amount_cents: 80)] }

      it "only allocates a fee to wallets whose allowed_fee_types include its type" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({wallet_b => 0, wallet_a => 80})
      end
    end

    context "when a wallet currency does not match the fee currency" do
      let(:wallet_b) { create(:wallet, customer:, organization:, currency: "USD", balance_cents: 1000, priority: 1) }
      let(:wallet_a) { create(:wallet, customer:, organization:, currency: "EUR", balance_cents: 1000, priority: 2) }
      let(:current_usage_fees) { [usage_fee(amount_cents: 80, currency: "EUR")] }

      it "only allocates to wallets matching the fee currency" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({wallet_b => 0, wallet_a => 80})
      end
    end

    context "with a zero-balance non-threshold wallet in the middle of the cascade" do
      let(:w1) { create(:wallet, customer:, organization:, balance_cents: 0, priority: 1) }
      let(:w2) { create(:wallet, customer:, organization:, balance_cents: 50, priority: 2) }
      let(:w3) { create(:wallet, customer:, organization:, balance_cents: 50, priority: 3) }
      let(:wallets) { [w1, w2, w3] }
      let(:current_usage_fees) { [usage_fee(amount_cents: 80)] }

      it "skips the depleted wallet instead of forcing it negative" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({w1 => 0, w2 => 50, w3 => 30})
      end
    end

    context "with two fees on different metrics competing for the same wallets" do
      let(:current_usage_fees) do
        [usage_fee(amount_cents: 40, charge: create(:standard_charge, organization:)),
          usage_fee(amount_cents: 40, charge: create(:standard_charge, organization:))]
      end

      it "accounts for the first fee's allocation when the second fee reuses a wallet" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({wallet_b => 50, wallet_a => 30})
      end
    end

    context "with a subscription fee that has no charge" do
      let(:billable_metric) { create(:billable_metric, organization:) }
      let(:current_usage_fees) { [create(:fee, subscription:, organization:, invoice:, amount_cents: 80, taxes_amount_cents: 0, amount_currency: "EUR")] }

      before { create(:wallet_target, wallet: wallet_b, billable_metric:, organization:) }

      it "bypasses the metric-targeted wallet and lands on the unrestricted one" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({wallet_b => 0, wallet_a => 80})
      end
    end

    context "when a fee is already fully covered by progressive billing (net usage of zero)" do
      let(:charge) { create(:standard_charge, organization:) }
      let(:current_usage_fees) { [usage_fee(amount_cents: 80, charge:)] }
      let(:progressive_billing_fees) do
        [create(:charge_fee, charge:, subscription:, organization:, invoice:,
          amount_cents: 80, taxes_amount_cents: 0, precise_coupons_amount_cents: 0, amount_currency: "EUR")]
      end

      it "drops the fully-billed fee key and allocates nothing" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({wallet_b => 0, wallet_a => 0})
      end
    end

    context "when progressive billing exceeds one metric's usage" do
      let(:charge1) { create(:standard_charge, organization:) }
      let(:charge2) { create(:standard_charge, organization:) }
      let(:current_usage_fees) { [usage_fee(amount_cents: 80, charge: charge1), usage_fee(amount_cents: 100, charge: charge2)] }
      let(:progressive_billing_fees) do
        [create(:charge_fee, charge: charge2, subscription:, organization:, invoice:,
          amount_cents: 150, taxes_amount_cents: 0, precise_coupons_amount_cents: 0, amount_currency: "EUR")]
      end

      it "lets the over-billed key offset the other keys, like billing credits offset the invoice" do
        # net = 80 + (100 - 150) = 30, matching what billing would deduct from wallets
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({wallet_b => 30, wallet_a => 0})
      end
    end

    context "when a fee targets a wallet code that matches no wallet" do
      around { |test| lago_premium! { test.run } }

      let(:customer) { create(:customer, organization:) }
      let(:organization) { create(:organization, premium_integrations: ["events_targeting_wallets"]) }
      let(:charge) { create(:standard_charge, organization:, accepts_target_wallet: true) }
      let(:current_usage_fees) do
        [create(:charge_fee, charge:, subscription:, organization:, invoice:, amount_cents: 80,
          taxes_amount_cents: 0, amount_currency: "EUR", grouped_by: {"target_wallet_code" => "missing-wallet"})]
      end

      it "allocates the fee to no wallet, matching billing where no wallet covers it" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({wallet_b => 0, wallet_a => 0})
      end
    end

    context "when a fee targets a wallet whose balance is smaller than the fee" do
      around { |test| lago_premium! { test.run } }

      let(:customer) { create(:customer, organization:) }
      let(:organization) { create(:organization, premium_integrations: ["events_targeting_wallets"]) }
      let(:charge) { create(:standard_charge, organization:, accepts_target_wallet: true) }
      let(:wallet_b) { create(:wallet, customer:, organization:, code: "wallet-b", balance_cents: 50, priority: 1) }
      let(:current_usage_fees) do
        [create(:charge_fee, charge:, subscription:, organization:, invoice:, amount_cents: 80,
          taxes_amount_cents: 0, amount_currency: "EUR", grouped_by: {"target_wallet_code" => "wallet-b"})]
      end

      it "lets the targeted wallet absorb the full amount and go negative, never spilling onto other wallets" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({wallet_b => 80, wallet_a => 0})
      end
    end

    context "when a wallet's in-memory balance is stale" do
      let(:current_usage_fees) { [usage_fee(amount_cents: 80)] }

      # Simulate a concurrent DecreaseService: the in-memory object is stale, the DB is authoritative.
      before { wallet_b.balance_cents = 999_99 }

      it "caps against the balance re-read from the database, not the stale value" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({wallet_b => 50, wallet_a => 30})
      end
    end

    context "when there is no usage" do
      let(:current_usage_fees) { [] }

      it "allocates zero to every wallet" do
        expect(result).to be_success
        expect(result.wallet_allocations).to eq({wallet_b => 0, wallet_a => 0})
      end
    end

    describe "with the top_prio_wallet_stamping flag" do
      around { |test| lago_premium! { test.run } }

      let(:flags) { ["top_prio_wallet_stamping"] }
      let(:integrations) { ["events_targeting_wallets"] }
      let(:organization) { create(:organization, premium_integrations: integrations, feature_flags: flags, clickhouse_events_store: true) }
      let(:customer) { create(:customer, organization:) }
      let(:charge) { create(:standard_charge, organization:, accepts_target_wallet: true) }
      let(:wallet_types) { [] }
      let(:wallet_x) { create(:wallet, customer:, organization:, code: "wallet-x", balance_cents: 50, priority: 1, allowed_fee_types: wallet_types) }
      let(:wallet_y) { create(:wallet, customer:, organization:, code: "wallet-y", balance_cents: 150, priority: 2) }
      let(:wallet_z) { create(:wallet, customer:, organization:, code: "wallet-z", balance_cents: 100, priority: 3) }
      let(:wallets) { [wallet_x, wallet_y, wallet_z] }
      let(:target) { "wallet-y" }
      let(:usage) { 80 }
      let(:current_usage_fees) do
        [create(:charge_fee, charge:, subscription:, organization:, invoice:, amount_cents: usage,
          taxes_amount_cents: 0, amount_currency: "EUR", grouped_by: {"target_wallet_code" => target})]
      end

      context "when the target wallet can pay the whole fee" do
        it "pays from the target, whatever its priority" do
          expect(result.wallet_allocations).to eq({wallet_x => 0, wallet_y => 80, wallet_z => 0})
        end
      end

      context "when the target wallet cannot pay the whole fee" do
        let(:usage) { 200 }

        it "falls through to the other wallets in priority order" do
          expect(result.wallet_allocations).to eq({wallet_x => 50, wallet_y => 150, wallet_z => 0})
        end
      end

      context "when no wallet has the target code" do
        let(:target) { "ghost" }

        it "allocates the fee as an untargeted fee" do
          expect(result.wallet_allocations).to eq({wallet_x => 50, wallet_y => 30, wallet_z => 0})
        end
      end

      context "when the target wallet is limited to another fee type" do
        let(:wallet_y) { create(:wallet, customer:, organization:, code: "wallet-y", balance_cents: 150, priority: 2, allowed_fee_types: %w[subscription]) }

        it "still pays its targeted fee" do
          expect(result.wallet_allocations).to eq({wallet_x => 0, wallet_y => 80, wallet_z => 0})
        end
      end

      context "when a fall-through wallet is limited to another fee type" do
        let(:usage) { 200 }
        let(:wallet_types) { %w[subscription] }

        it "does not pay" do
          expect(result.wallet_allocations).to eq({wallet_x => 0, wallet_y => 150, wallet_z => 50})
        end
      end

      context "when a fall-through wallet is limited to another billable metric" do
        let(:usage) { 200 }

        before { create(:wallet_target, wallet: wallet_x, organization:, billable_metric: create(:billable_metric, organization:)) }

        it "does not pay" do
          expect(result.wallet_allocations).to eq({wallet_x => 0, wallet_y => 150, wallet_z => 50})
        end
      end

      context "when every wallet is drained" do
        let(:usage) { 500 }

        it "puts the overflow on the last wallet of the target-first order" do
          expect(result.wallet_allocations).to eq({wallet_x => 50, wallet_y => 150, wallet_z => 300})
        end
      end

      context "when every wallet is drained and the target has the lowest priority" do
        let(:target) { "wallet-z" }
        let(:usage) { 500 }

        it "puts the overflow on the last wallet of the target-first order, not on the target" do
          expect(result.wallet_allocations).to eq({wallet_x => 50, wallet_y => 350, wallet_z => 100})
        end
      end

      context "when only the target wallet applies to the fee" do
        let(:wallet_types) { %w[subscription] }
        let(:wallet_z) { create(:wallet, customer:, organization:, code: "wallet-z", balance_cents: 100, priority: 3, allowed_fee_types: %w[subscription]) }
        let(:usage) { 500 }

        it "puts the overflow on the target, as without the flag" do
          expect(result.wallet_allocations).to eq({wallet_x => 0, wallet_y => 500, wallet_z => 0})
        end
      end

      context "when the target wallet has an active threshold-based recurring rule" do
        let(:usage) { 200 }

        before { create(:recurring_transaction_rule, wallet: wallet_y, organization:, trigger: :threshold) }

        it "absorbs everything, as it does today" do
          expect(result.wallet_allocations).to eq({wallet_x => 0, wallet_y => 200, wallet_z => 0})
        end
      end

      context "when a wallet after the target has an active threshold-based recurring rule" do
        let(:usage) { 200 }

        before { create(:recurring_transaction_rule, wallet: wallet_x, organization:, trigger: :threshold) }

        it "absorbs what the target cannot pay" do
          expect(result.wallet_allocations).to eq({wallet_x => 50, wallet_y => 150, wallet_z => 0})
        end
      end

      context "when the flag is off" do
        let(:flags) { [] }
        let(:usage) { 200 }

        it "keeps the targeted fee on its wallet, which goes negative" do
          expect(result.wallet_allocations).to eq({wallet_x => 0, wallet_y => 200, wallet_z => 0})
        end
      end

      context "when events_targeting_wallets is off" do
        before do
          current_usage_fees
          organization.update!(premium_integrations: [])
        end

        it "ignores the target code, flag or not" do
          expect(result.wallet_allocations).to eq({wallet_x => 50, wallet_y => 30, wallet_z => 0})
        end
      end

      context "with billable metric amounts" do
        let(:with_billable_metric_amounts) { true }
        let(:usage) { 200 }
        let(:billable_metric_id) { charge.billable_metric_id }
        let(:period) { "2022-08-01T00:00:00Z" }

        it "keeps the targeted key on whichever wallet paid" do
          expect(result.billable_metric_amounts).to eq({
            wallet_x => {subscription.id => {period => {"#{billable_metric_id}/wallet-y" => 50}}},
            wallet_y => {subscription.id => {period => {"#{billable_metric_id}/wallet-y" => 150}}},
            wallet_z => {}
          })
        end
      end

      context "when last period's draft invoice is still in its grace period" do
        let(:with_billable_metric_amounts) { true }
        let(:other_charge) { create(:standard_charge, organization:) }
        let(:wallets) { [wallet_x, wallet_y] }
        let(:target) { "wallet-x" }
        let(:usage) { 30 }
        let(:draft_invoices_fees) do
          [create(:charge_fee, charge: other_charge, subscription:, organization:, invoice:, amount_cents: 50, taxes_amount_cents: 0,
            amount_currency: "EUR", properties: {"charges_from_datetime" => "2022-07-01T00:00:00Z", "charges_to_datetime" => "2022-07-31T23:59:59Z"})]
        end
        let(:current_usage_fees) do
          [create(:charge_fee, charge:, subscription:, organization:, invoice:, amount_cents: usage, taxes_amount_cents: 0, amount_currency: "EUR",
            grouped_by: {"target_wallet_code" => target}, properties: {"charges_from_datetime" => "2022-08-01T00:00:00Z", "charges_to_datetime" => "2022-08-31T23:59:59Z"})]
        end

        it "covers the older period before the targeted usage of the newer one" do
          expect(result.billable_metric_amounts).to eq({
            wallet_x => {subscription.id => {"2022-07-01T00:00:00Z" => {other_charge.billable_metric_id => 50}}},
            wallet_y => {subscription.id => {"2022-08-01T00:00:00Z" => {"#{charge.billable_metric_id}/wallet-x" => 30}}}
          })
        end
      end
    end
  end
end
