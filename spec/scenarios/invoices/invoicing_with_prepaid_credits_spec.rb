# frozen_string_literal: true

require "rails_helper"

describe "Invoicing with prepaid credits", :premium do
  let(:organization) { create(:organization, :with_static_values, webhook_url: nil) }
  let(:customer) { create(:customer, :with_static_values, organization:) }
  let(:billable_metric_1) { create(:billable_metric, organization:, code: "count_1") }
  let(:billable_metric_2) { create(:billable_metric, organization:, code: "count_2") }
  let(:other_billable_metric) { create(:sum_billable_metric, organization:) }
  let(:plan) { create(:plan, organization:, amount_cents: 0) }
  let(:tax) { create(:tax, rate: 24, organization:) }
  let(:external_subscription_id) { SecureRandom.uuid }

  before do
    charge_1 = create(:standard_charge, plan:, billable_metric: billable_metric_1, pay_in_advance: true, properties: {amount: "14.29"})
    create(:charge_applied_tax, charge: charge_1, tax:)

    charge_2 = create(:standard_charge, plan:, billable_metric: billable_metric_2, pay_in_advance: true, properties: {amount: "14.27"})
    create(:charge_applied_tax, charge: charge_2, tax:)

    create(:standard_charge, plan:, billable_metric: other_billable_metric, pay_in_advance: true, properties: {amount: "10"})

    create_subscription({
      external_customer_id: customer.external_id,
      external_id: external_subscription_id,
      plan_code: plan.code
    })
  end

  context "with limitations" do
    it "invoices a customer with prepaid credits" do
      wallet = setup_wallet

      expect(customer.invoices.count).to eq(0)

      test_invoice_with_non_applicable_billable_metric(wallet)
      test_invoice_with_applicable_billable_metric(wallet)
    end

    private

    def setup_wallet
      create_wallet({
        external_customer_id: customer.external_id,
        rate_amount: "1",
        currency: "EUR",
        granted_credits: "39.00",
        invoice_requires_successful_payment: false,
        applies_to: {billable_metric_codes: [billable_metric_1.code, billable_metric_2.code]}
      }, as: :model)
    end

    def test_invoice_with_non_applicable_billable_metric(wallet)
      expect do
        create_event({
          code: other_billable_metric.code,
          external_customer_id: customer.external_id,
          external_subscription_id: external_subscription_id,
          properties: {item_id: "1"}
        })
      end.to change { customer.invoices.count }.by(1)

      invoice = customer.invoices.last
      expect(invoice.prepaid_credit_amount_cents).to eq(0)
    end

    def test_invoice_with_applicable_billable_metric(wallet)
      expect do
        create_event({
          code: billable_metric_1.code,
          external_customer_id: customer.external_id,
          external_subscription_id: external_subscription_id,
          properties: {}
        })
      end.to change { customer.invoices.count }.by(1)

      invoice = customer.invoices.order(:created_at).last

      expect(invoice.total_amount_cents).to eq(0)
      expect(invoice.sub_total_including_taxes_amount.to_d).to eq(17.72)
      expect(invoice.prepaid_credit_amount.to_d).to eq(17.72)

      wallet.reload

      expect(wallet.credits_balance).to eq(21.28)
      expect(wallet.balance.to_d).to eq(21.28)

      expect do
        create_event({
          code: billable_metric_2.code,
          external_customer_id: customer.external_id,
          external_subscription_id: external_subscription_id,
          properties: {}
        })
      end.to change { customer.invoices.count }.by(1)

      invoice = customer.invoices.order(:created_at).last

      expect(invoice.total_amount.to_d).to eq(0)
      expect(invoice.sub_total_including_taxes_amount.to_d).to eq(17.69)
      expect(invoice.prepaid_credit_amount.to_d).to eq(17.69)

      wallet.reload

      expect(wallet.credits_balance).to eq(3.59)
      expect(wallet.balance.to_d).to eq(3.59)
    end

    context "when several wallets pay fees with a fraction of a cent" do
      let(:fractional_customer) { create(:customer, organization:, currency: "EUR") }
      let(:fractional_plan) { create(:plan, organization:, amount_cents: 0, amount_currency: "EUR", interval: "monthly", pay_in_advance: false) }
      let(:metric_a) { create(:billable_metric, organization:, code: "fractional_a") }
      let(:metric_b) { create(:billable_metric, organization:, code: "fractional_b") }
      let(:metric_c) { create(:billable_metric, organization:, code: "fractional_c") }
      let(:fractional_subscription_id) { SecureRandom.uuid }

      it "rounds the wallets together when three wallets pay three fees" do
        metrics = [metric_a, metric_b, metric_c]
        metrics.each { |metric| create(:standard_charge, plan: fractional_plan, billable_metric: metric, properties: {amount: "10"}) }

        wallets = travel_to(DateTime.new(2026, 1, 1)) do
          subscribe_with_coupon(coupon_amount_cents: 2)

          [
            create_fractional_wallet(billable_metric_codes: [metric_a.code], priority: 1),
            create_fractional_wallet(billable_metric_codes: [metric_b.code], priority: 2),
            create_fractional_wallet(priority: 3)
          ].tap { metrics.each { |metric| send_fractional_event(metric) } }
        end

        travel_to(DateTime.new(2026, 2, 1)) { perform_billing }

        invoice = fractional_customer.invoices.subscription.sole
        expect(invoice).to be_finalized
        expect(invoice.prepaid_credit_amount_cents).to eq(2998) # 3 x 1000 fees - 2 coupon
        expect(invoice.total_amount_cents).to eq(0)

        # Each fee is 1000 - 2/3 = 999.333 cents, rounded on the running total in priority order:
        # A: round(999.333) = 999; B: round(1998.667) - 999 = 1000 > 999.333, so floor(1998.667) - 999 = 999;
        # unlimited (last): round(2998) - 1998 = 1000
        expect(outbound_amounts(wallets, invoice)).to eq([9.99, 9.99, 10.00].map { BigDecimal(it.to_s) })
      end

      it "keeps the limited wallet within its fee when two wallets pay two half-cent fees" do
        metrics = [metric_a, metric_b]
        metrics.each { |metric| create(:standard_charge, plan: fractional_plan, billable_metric: metric, properties: {amount: "10"}) }

        wallets = travel_to(DateTime.new(2026, 1, 1)) do
          subscribe_with_coupon(coupon_amount_cents: 3)

          [
            create_fractional_wallet(billable_metric_codes: [metric_a.code], priority: 1),
            create_fractional_wallet(priority: 2)
          ].tap { metrics.each { |metric| send_fractional_event(metric) } }
        end

        travel_to(DateTime.new(2026, 2, 1)) { perform_billing }

        invoice = fractional_customer.invoices.subscription.sole
        expect(invoice).to be_finalized
        expect(invoice.prepaid_credit_amount_cents).to eq(1997) # 2 x 1000 fees - 3 coupon
        expect(invoice.total_amount_cents).to eq(0)

        # Each fee is 1000 - 3/2 = 998.5 cents. A: round(998.5) = 999 > 998.5 and the unlimited wallet
        # can take the cent, so floor(998.5) = 998; unlimited (last): round(1997) - 998 = 999
        expect(outbound_amounts(wallets, invoice)).to eq([9.98, 9.99].map { BigDecimal(it.to_s) })
      end

      private

      def subscribe_with_coupon(coupon_amount_cents:)
        create_subscription({
          external_customer_id: fractional_customer.external_id,
          external_id: fractional_subscription_id,
          plan_code: fractional_plan.code
        })

        create_coupon({
          name: "fractional_coupon",
          code: "fractional_coupon",
          coupon_type: "fixed_amount",
          frequency: "once",
          amount_cents: coupon_amount_cents,
          amount_currency: "EUR",
          expiration: "no_expiration",
          reusable: false
        })
        apply_coupon({external_customer_id: fractional_customer.external_id, coupon_code: "fractional_coupon"})
      end

      def create_fractional_wallet(priority:, billable_metric_codes: nil)
        params = {
          external_customer_id: fractional_customer.external_id,
          code: "fractional_wallet_#{priority}",
          rate_amount: "1",
          currency: "EUR",
          granted_credits: "100",
          invoice_requires_successful_payment: false,
          priority:
        }
        params[:applies_to] = {billable_metric_codes:} if billable_metric_codes

        create_wallet(params, as: :model)
      end

      def send_fractional_event(metric)
        create_event({
          code: metric.code,
          external_customer_id: fractional_customer.external_id,
          external_subscription_id: fractional_subscription_id,
          properties: {}
        })
      end

      def outbound_amounts(wallets, invoice)
        wallets.map { |wallet| wallet.wallet_transactions.outbound.where(invoice:).sole.amount }
      end
    end
  end
end
