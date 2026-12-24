# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::ThresholdTopUp::Eligibility do
  subject(:eligibility) { described_class.new(wallet:) }

  let(:organization) { create(:organization) }
  let(:customer_attributes) { {} }
  let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "EUR", **customer_attributes) }
  let(:contract_traits) { [] }
  let(:ended_at) { nil }
  let(:contract) { create(:contract, *contract_traits, organization:, customer:, started_at: 1.month.ago, ended_at:) }
  let(:ongoing_balance_cents) { 2_500 }
  let(:last_ongoing_balance_sync_at) { 1.hour.ago }
  let(:wallet_attributes) { {} }
  let(:wallet) do
    create(
      :catalog_wallet,
      organization:,
      customer:,
      contract:,
      balance_cents: 9_000,
      ongoing_balance_cents:,
      last_ongoing_balance_sync_at:,
      **wallet_attributes
    )
  end
  let(:threshold_amount_cents) { 3_000 }
  let(:purchase_amount_cents) { 5_500 }
  let(:invoice_requires_successful_payment) { false }
  let(:allocation_attributes) { {} }
  let(:credit_allocation) do
    create(
      :catalog_wallet_credit_allocation,
      :ongoing_balance,
      organization:,
      catalog_wallet: wallet,
      threshold_amount_cents:,
      credit_amount_cents: 7_000,
      purchase_amount_cents:,
      invoice_requires_successful_payment:,
      **allocation_attributes
    )
  end

  before { credit_allocation }

  describe "#credit_allocation" do
    it "returns the wallet's ongoing-balance credit allocation" do
      expect(eligibility.credit_allocation).to eq(credit_allocation)
    end

    context "with only a billing-cycle credit allocation" do
      let(:credit_allocation) { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: wallet) }

      it "returns nil" do
        expect(eligibility.credit_allocation).to be_nil
      end
    end
  end

  describe "#live?" do
    it "returns true" do
      expect(eligibility.live?).to be(true)
    end

    context "with a terminated contract" do
      let(:contract_traits) { [:terminated] }

      it "returns false" do
        expect(eligibility.live?).to be(false)
      end
    end

    context "with a pending contract" do
      let(:contract_traits) { [:pending] }

      it "returns false" do
        expect(eligibility.live?).to be(false)
      end
    end

    context "with an active contract whose end has passed" do
      let(:ended_at) { 1.minute.ago }

      it "returns false" do
        expect(eligibility.live?).to be(false)
      end
    end

    context "with an active contract whose end is ahead" do
      let(:ended_at) { 1.day.from_now }

      it "returns true" do
        expect(eligibility.live?).to be(true)
      end
    end

    context "with a terminated wallet" do
      let(:wallet_attributes) { {terminated_at: 1.minute.ago} }

      it "returns false" do
        expect(eligibility.live?).to be(false)
      end
    end

    context "with a discarded wallet" do
      let(:wallet_attributes) { {deleted_at: Time.current} }

      it "returns false" do
        expect(eligibility.live?).to be(false)
      end
    end

    context "with a never-refreshed wallet" do
      let(:last_ongoing_balance_sync_at) { nil }

      it "returns false" do
        expect(eligibility.live?).to be(false)
      end
    end

    context "with a discarded credit allocation" do
      let(:allocation_attributes) { {deleted_at: Time.current} }

      it "returns false" do
        expect(eligibility.live?).to be(false)
      end
    end

    context "with only a billing-cycle credit allocation" do
      let(:credit_allocation) { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: wallet) }

      it "returns false" do
        expect(eligibility.live?).to be(false)
      end
    end
  end

  describe "#due?" do
    it "returns true below the threshold" do
      expect(eligibility.due?).to be(true)
    end

    context "with an ongoing balance equal to the threshold" do
      let(:ongoing_balance_cents) { 3_000 }

      it "returns true" do
        expect(eligibility.due?).to be(true)
      end
    end

    context "with an ongoing balance above the threshold" do
      let(:ongoing_balance_cents) { 3_001 }

      it "returns false" do
        expect(eligibility.due?).to be(false)
      end
    end

    context "with a negative ongoing balance" do
      let(:ongoing_balance_cents) { -1_200 }

      it "returns true" do
        expect(eligibility.due?).to be(true)
      end
    end

    context "with a threshold of 0" do
      let(:threshold_amount_cents) { 0 }

      context "with an ongoing balance of 0" do
        let(:ongoing_balance_cents) { 0 }

        it "returns true" do
          expect(eligibility.due?).to be(true)
        end
      end
    end

    context "with a pending explicit top-up" do
      let(:pending_credit_amount_cents) { 900 }

      before do
        create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, credit_amount_cents: pending_credit_amount_cents)
      end

      it "returns false when it lifts the balance above the threshold" do
        expect(eligibility.due?).to be(false) # 2_500 + 900 = 3_400 > 3_000
      end

      context "with a credit that keeps the balance at or below the threshold" do
        let(:pending_credit_amount_cents) { 400 }

        it "returns true" do
          expect(eligibility.due?).to be(true) # 2_500 + 400 = 2_900 <= 3_000
        end

        context "with a second pending explicit top-up" do
          before do
            create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, credit_amount_cents: 400)
          end

          it "returns false" do
            expect(eligibility.due?).to be(false) # 2_500 + 400 + 400 = 3_300 > 3_000
          end
        end
      end
    end

    context "with a pending explicit top-up on another wallet" do
      let(:other_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }

      before do
        create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: other_wallet, credit_amount_cents: 900)
      end

      it "returns true" do
        expect(eligibility.due?).to be(true)
      end
    end

    context "with a failed inbound entry" do
      before do
        create(:catalog_wallet_transaction, :failed, organization:, catalog_wallet: wallet, credit_amount_cents: 900)
      end

      it "returns true" do
        expect(eligibility.due?).to be(true)
      end
    end

    context "with a pending outbound entry" do
      before do
        create(:catalog_wallet_transaction, :invoice_application, :pending, organization:, catalog_wallet: wallet, credit_amount_cents: 900)
      end

      it "returns true" do
        expect(eligibility.due?).to be(true)
      end
    end

    context "with automatic top-ups that are no longer pending" do
      before do
        create(
          :catalog_wallet_transaction, :ongoing_balance, organization:, catalog_wallet: wallet, credit_allocation:,
          settled_at: 2.hours.ago
        )
        create(
          :catalog_wallet_transaction, :ongoing_balance, :failed, organization:, catalog_wallet: wallet, credit_allocation:,
          failed_at: 2.hours.ago
        )
      end

      it "returns true" do
        expect(eligibility.due?).to be(true)
      end
    end

    context "with a pending automatic top-up" do
      before do
        create(
          :catalog_wallet_transaction,
          :pending,
          :ongoing_balance,
          organization:,
          catalog_wallet: wallet,
          credit_allocation: wallet.credit_allocations.sole,
          credit_amount_cents: 100
        )
      end

      it "returns false" do
        expect(eligibility.due?).to be(false) # 2_500 + 100 = 2_600 would still be due without the pending check
      end
    end

    context "with a failed automatic paid top-up" do
      let(:failed_at) { 30.minutes.ago }

      before do
        create(:catalog_wallet_transaction, :failed, :ongoing_balance, organization:, catalog_wallet: wallet, credit_allocation:, failed_at:)
      end

      it "returns false" do
        expect(eligibility.due?).to be(false)
      end

      context "with an older failed automatic paid top-up" do
        before do
          create(
            :catalog_wallet_transaction,
            :failed,
            :ongoing_balance,
            organization:,
            catalog_wallet: wallet,
            credit_allocation:,
            failed_at: 61.minutes.ago
          )
        end

        it "returns false" do
          expect(eligibility.due?).to be(false)
        end
      end

      context "when the pause has just ended" do
        let(:failed_at) { 1.hour.ago }

        around { |example| freeze_time { example.run } }

        it "returns true" do
          expect(eligibility.due?).to be(true)
        end
      end

      context "with the failure more than an hour ago" do
        let(:failed_at) { 61.minutes.ago }

        it "returns true" do
          expect(eligibility.due?).to be(true)
        end

        context "with a newer failed automatic paid top-up" do
          before do
            create(
              :catalog_wallet_transaction,
              :failed,
              :ongoing_balance,
              organization:,
              catalog_wallet: wallet,
              credit_allocation:,
              failed_at: 30.minutes.ago
            )
          end

          it "returns false" do
            expect(eligibility.due?).to be(false)
          end
        end
      end

      context "with a paid explicit top-up settled since the failure" do
        before do
          create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, purchase_amount_cents: 3_000, settled_at: 10.minutes.ago)
        end

        it "returns true" do
          expect(eligibility.due?).to be(true)
        end
      end

      context "with a paid explicit top-up settled before the failure" do
        before do
          create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, purchase_amount_cents: 3_000, settled_at: 40.minutes.ago)
        end

        it "returns false" do
          expect(eligibility.due?).to be(false)
        end
      end

      context "with a free top-up settled since the failure" do
        before do
          create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, purchase_amount_cents: 0, settled_at: 10.minutes.ago)
        end

        it "returns false" do
          expect(eligibility.due?).to be(false)
        end
      end

      context "with a free credit allocation" do
        let(:purchase_amount_cents) { 0 }

        it "returns true" do
          expect(eligibility.due?).to be(true)
        end
      end
    end

    context "with a failed automatic free top-up" do
      before do
        create(
          :catalog_wallet_transaction,
          :failed,
          :ongoing_balance,
          organization:,
          catalog_wallet: wallet,
          credit_allocation:,
          purchase_amount_cents: 0,
          failed_at: 30.minutes.ago
        )
      end

      it "returns true" do
        expect(eligibility.due?).to be(true)
      end
    end

    context "with a failed explicit paid top-up" do
      before do
        create(:catalog_wallet_transaction, :failed, organization:, catalog_wallet: wallet, purchase_amount_cents: 3_000, failed_at: 30.minutes.ago)
      end

      it "returns true" do
        expect(eligibility.due?).to be(true)
      end
    end

    context "with a customer tax error" do
      before { create(:error_detail, owner: customer, organization:, error_code: :tax_error) }

      it "returns false" do
        expect(eligibility.due?).to be(false)
      end

      context "with a free credit allocation" do
        let(:purchase_amount_cents) { 0 }

        it "returns true" do
          expect(eligibility.due?).to be(true)
        end
      end
    end

    context "with a partner-account customer" do
      let(:customer_attributes) { {account_type: "partner"} }

      it "returns false" do
        expect(eligibility.due?).to be(false)
      end

      context "with the revenue share integration", :premium do
        let(:organization) { create(:organization, premium_integrations: %w[revenue_share]) }

        it "returns true" do
          expect(eligibility.due?).to be(true)
        end
      end

      context "with a free credit allocation" do
        let(:purchase_amount_cents) { 0 }

        it "returns true" do
          expect(eligibility.due?).to be(true)
        end
      end
    end

    context "with a tax error on an invoice of the customer" do
      before { create(:error_detail, owner: create(:invoice, organization:, customer:), organization:, error_code: :tax_error) }

      it "returns true" do
        expect(eligibility.due?).to be(true)
      end
    end

    context "with a credit allocation that waits for payment" do
      let(:invoice_requires_successful_payment) { true }
      let(:stripe_provider) { create(:stripe_provider, organization:) }
      let(:customer_attributes) { {payment_provider: "stripe", payment_provider_code: stripe_provider.code} }
      let(:provider_customer_id) { "cus_123456789" }
      let(:provider_payment_methods) { %w[card] }
      let(:stripe_customer_attributes) { {} }
      let(:stripe_customer) do
        create(
          :stripe_customer,
          customer:,
          payment_provider: stripe_provider,
          provider_customer_id:,
          provider_payment_methods:,
          **stripe_customer_attributes
        )
      end
      let(:default_payment_method) { create(:payment_method, payment_provider_customer: stripe_customer, provider_method_type: "card") }

      before do
        stripe_customer
        default_payment_method
      end

      it "returns true with a default card" do
        expect(eligibility.due?).to be(true)
      end

      context "with an ongoing balance above the threshold" do
        let(:ongoing_balance_cents) { 3_001 }

        it "returns false without reading the failures, the tax errors or the payment setup" do
          statements = capture_sql { expect(eligibility.due?).to be(false) }

          guard_reads = /"failed_at"|"error_details"|"payment_providers"|"payment_provider_customers"|"payment_methods"/
          expect(statements.grep(guard_reads)).to eq([])
        end
      end

      context "without a payment provider" do
        let(:customer_attributes) { {} }
        let(:stripe_customer) { nil }
        let(:default_payment_method) { nil }

        it "allows a pending top-up" do
          expect(eligibility.due?).to be(true)
        end

        context "with a revenue-share partner account", :premium do
          let(:organization) { create(:organization, premium_integrations: %w[revenue_share]) }
          let(:customer_attributes) { {account_type: "partner"} }

          it "does not start a payment-gated top-up" do
            expect(eligibility.due?).to be(false)
          end
        end

        context "with a credit allocation that does not wait for payment" do
          let(:invoice_requires_successful_payment) { false }

          it "returns true" do
            expect(eligibility.due?).to be(true)
          end
        end

        context "with a free credit allocation" do
          let(:purchase_amount_cents) { 0 }

          it "returns true" do
            expect(eligibility.due?).to be(true)
          end
        end
      end

      context "with a provider customer the customer is no longer linked to" do
        let(:customer_attributes) { {payment_provider: nil, payment_provider_code: nil} }

        it "allows a pending top-up without the old provider" do
          expect(eligibility.due?).to be(true)
        end
      end

      context "with a blank provider customer id" do
        let(:provider_customer_id) { nil }

        it "returns false" do
          expect(eligibility.due?).to be(false)
        end
      end

      context "without a provider customer" do
        let(:stripe_customer) { nil }
        let(:default_payment_method) { nil }

        it "returns false" do
          expect(eligibility.due?).to be(false)
        end
      end

      context "without a default payment method" do
        let(:default_payment_method) do
          create(:payment_method, payment_provider_customer: stripe_customer, provider_method_type: "card", is_default: false)
        end

        it "returns false" do
          expect(eligibility.due?).to be(false)
        end
      end

      context "with a Stripe customer charged through its cash balance only" do
        let(:provider_payment_methods) { %w[customer_balance] }
        let(:default_payment_method) { nil }

        it "returns true" do
          expect(eligibility.due?).to be(true)
        end
      end

      context "with a payment method being backfilled" do
        let(:stripe_customer_attributes) { {payment_method_id: "pm_legacy"} }
        let(:default_payment_method) { nil }

        it "returns true" do
          expect(eligibility.due?).to be(true)
        end

        context "with the backfilled payment method recorded" do
          let(:default_payment_method) do
            create(:payment_method, payment_provider_customer: stripe_customer, provider_method_id: "pm_legacy", is_default: false)
          end

          it "returns false" do
            expect(eligibility.due?).to be(false)
          end
        end
      end

      context "with a partner-account customer", :premium do
        let(:organization) { create(:organization, premium_integrations: %w[revenue_share]) }
        let(:customer_attributes) { {payment_provider: "stripe", payment_provider_code: stripe_provider.code, account_type: "partner"} }

        it "returns false" do
          expect(eligibility.due?).to be(false)
        end
      end

      context "with a Stripe customer paying by shared payment token only" do
        let(:provider_payment_methods) { %w[shared_payment_token] }

        it "returns false with a default card" do
          expect(eligibility.due?).to be(false)
        end

        context "with a shared payment token as the default payment method" do
          let(:default_payment_method) do
            create(:payment_method, payment_provider_customer: stripe_customer, provider_method_type: "shared_payment_token")
          end

          it "returns true" do
            expect(eligibility.due?).to be(true)
          end
        end

        context "with a payment method being backfilled" do
          let(:stripe_customer_attributes) { {payment_method_id: "pm_legacy"} }
          let(:default_payment_method) { nil }

          it "returns false" do
            expect(eligibility.due?).to be(false)
          end
        end
      end

      context "with two Stripe providers" do
        let(:customer_attributes) { {payment_provider: "stripe", payment_provider_code: nil} }

        before { create(:stripe_provider, organization:) }

        it "returns false without raising" do
          expect(eligibility.due?).to be(false)
        end
      end
    end
  end
end
