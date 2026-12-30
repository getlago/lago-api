# frozen_string_literal: true

require "rails_helper"

describe "Progressive billing invoices", :premium, transaction: false do
  let(:organization) { create(:organization, webhook_url: nil, email_settings: [], premium_integrations: ["progressive_billing"]) }
  let(:billing_entity) { create(:billing_entity, organization:) }
  let(:plan) { create(:plan, organization: organization, interval: "monthly", amount_cents: 31_00, pay_in_advance: false) }
  let(:upgrade_plan) { create(:plan, organization: organization, interval: "monthly", amount_cents: 62_000, pay_in_advance: false) }
  let(:downgrade_plan) { create(:plan, organization: organization, interval: "monthly", amount_cents: 31, pay_in_advance: false) }
  let(:customer) { create(:customer, organization:, billing_entity:, invoice_grace_period:) }
  let(:billable_metric) { create(:billable_metric, organization: organization, field_name: "total", aggregation_type: "sum_agg") }
  let(:charge) { create(:charge, plan: plan, billable_metric: billable_metric, charge_model: "standard", properties: {"amount" => "0.0002"}) }
  let(:usage_threshold) { create(:usage_threshold, plan: plan, amount_cents: 20000) }
  let(:usage_threshold2) { create(:usage_threshold, plan: plan, amount_cents: 50000) }
  let(:invoice_grace_period) { nil }

  before do
    usage_threshold
    charge
  end

  it "generates an invoice in the middle of the month and a final invoice at the end of the month" do
    time_0 = DateTime.new(2022, 12, 1)
    travel_to time_0 do
      create_subscription(
        {
          external_customer_id: customer.external_id,
          external_id: customer.external_id,
          plan_code: plan.code
        }
      )
    end
    subscription = customer.subscriptions.first

    travel_to time_0 + 5.days do
      ingest_event(subscription, billable_metric, 1000000)
      expect(Invoice.count).to eq(1)
      expect(Invoice.last.total_amount_cents).to eq(20000)
    end

    travel_to time_0 + 15.days do
      ingest_event(subscription, billable_metric, 1000000)
      expect(Invoice.count).to eq(1)
      progressive_billing_invoice = subscription.invoices.first
      expect(progressive_billing_invoice.total_amount_cents).to eq(20000)
    end

    travel_to time_0 + 1.month do
      perform_billing
      expect(Invoice.count).to eq(2)
      recurring_invoice = subscription.invoices.order(:created_at).last
      expect(recurring_invoice.total_amount_cents).to eq(31_00 + 20_000)
      expect(recurring_invoice.fees_amount_cents).to eq(31_00 + 40_000)
      expect(recurring_invoice.progressive_billing_credit_amount_cents).to eq(20_000)
    end
  end

  context "with several charges" do
    let(:billable_metric2) { create(:billable_metric, organization:, field_name: "total", aggregation_type: "sum_agg") }
    let(:charge2) { create(:charge, plan:, billable_metric: billable_metric2, charge_model: "standard", properties: {"amount" => "0.0001"}) }

    before { charge2 }

    it "renders on each final invoice fee the progressive billing credit applied to it" do
      time_0 = DateTime.new(2022, 12, 1)
      travel_to time_0 do
        create_subscription(
          {
            external_customer_id: customer.external_id,
            external_id: customer.external_id,
            plan_code: plan.code
          }
        )
      end
      subscription = customer.subscriptions.first

      travel_to time_0 + 5.days do
        ingest_event(subscription, billable_metric, 600_000) # 600_000 * 0.0002 = 120.00
        ingest_event(subscription, billable_metric2, 1_000_000) # 1_000_000 * 0.0001 = 100.00
        expect(Invoice.count).to eq(1)
        expect(Invoice.last.total_amount_cents).to eq(12_000 + 10_000)
      end

      travel_to time_0 + 15.days do
        ingest_event(subscription, billable_metric, 1_000_000) # 1_000_000 * 0.0002 = 200.00
        expect(Invoice.count).to eq(1)
      end

      progressive_billing_invoice = subscription.invoices.first

      travel_to time_0 + 1.month do
        perform_billing
        expect(Invoice.count).to eq(2)
      end

      recurring_invoice = subscription.invoices.order(:created_at).last
      expect(recurring_invoice.progressive_billing_credit_amount_cents).to eq(12_000 + 10_000)

      invoice_json = api_call(perform_jobs: false) { get_with_token(organization, "/api/v1/invoices/#{recurring_invoice.id}") }[:invoice]
      fees = invoice_json[:fees]
      charge_fees = fees.select { |fee| fee[:item][:type] == "charge" }.index_by { |fee| fee[:item][:code] }
      subscription_fee = fees.find { |fee| fee[:item][:type] == "subscription" }

      # charge: 120.00 + 200.00 billed, 120.00 already billed on the progressive billing invoice
      expect(charge_fees[billable_metric.code][:amount_cents]).to eq(12_000 + 20_000)
      expect(charge_fees[billable_metric.code][:progressive_billing_credit_amount_cents]).to eq(12_000)
      # charge2: 100.00 billed, all of it already billed on the progressive billing invoice
      expect(charge_fees[billable_metric2.code][:amount_cents]).to eq(10_000)
      expect(charge_fees[billable_metric2.code][:progressive_billing_credit_amount_cents]).to eq(10_000)
      expect(subscription_fee[:progressive_billing_credit_amount_cents]).to eq(0)
      expect(fees.sum { |fee| fee[:progressive_billing_credit_amount_cents] })
        .to eq(invoice_json[:progressive_billing_credit_amount_cents])
      expect(invoice_json[:progressive_billing_credit_amount_cents]).to eq(12_000 + 10_000)

      fee_json = api_call(perform_jobs: false) do
        get_with_token(organization, "/api/v1/fees/#{charge_fees[billable_metric.code][:lago_id]}")
      end[:fee]
      expect(fee_json[:progressive_billing_credit_amount_cents]).to eq(12_000)

      progressive_invoice_json = api_call(perform_jobs: false) do
        get_with_token(organization, "/api/v1/invoices/#{progressive_billing_invoice.id}")
      end[:invoice]
      expect(progressive_invoice_json[:fees].map { |fee| fee[:progressive_billing_credit_amount_cents] }).to eq([0, 0])
    end
  end

  context "with grace period enabled" do
    let(:invoice_grace_period) { 2 }

    it "generates an invoice in the middle of the month and a draft invoice at the end of the month" do
      time_0 = DateTime.new(2022, 12, 1)
      travel_to time_0 do
        create_subscription(
          {
            external_customer_id: customer.external_id,
            external_id: customer.external_id,
            plan_code: plan.code
          }
        )
      end
      subscription = customer.subscriptions.first

      travel_to time_0 + 5.days do
        ingest_event(subscription, billable_metric, 1000000)
        expect(Invoice.count).to eq(1)
        expect(Invoice.last.total_amount_cents).to eq(20000)
      end

      travel_to time_0 + 15.days do
        ingest_event(subscription, billable_metric, 1000000)
        expect(Invoice.count).to eq(1)
        progressive_billing_invoice = subscription.invoices.first
        expect(progressive_billing_invoice.total_amount_cents).to eq(20000)
      end

      travel_to time_0 + 1.month do
        perform_billing
        expect(Invoice.count).to eq(2)
        recurring_invoice = subscription.invoices.order(:created_at).last
        expect(recurring_invoice).to be_draft
        expect(recurring_invoice.total_amount_cents).to eq(31_00 + 20_000)
        expect(recurring_invoice.fees_amount_cents).to eq(31_00 + 40_000)
        expect(recurring_invoice.progressive_billing_credit_amount_cents).to eq(20_000)

        refresh_invoice(recurring_invoice)
        expect(recurring_invoice).to be_draft
        expect(recurring_invoice.total_amount_cents).to eq(31_00 + 20_000)
        expect(recurring_invoice.fees_amount_cents).to eq(31_00 + 40_000)
        expect(recurring_invoice.progressive_billing_credit_amount_cents).to eq(20_000)
      end
    end
  end

  it "generates an invoice in the middle of the month and terminates the subscription before the end of the month" do
    time_0 = DateTime.new(2022, 12, 1)
    travel_to time_0 do
      create_subscription(
        {
          external_customer_id: customer.external_id,
          external_id: customer.external_id,
          plan_code: plan.code
        }
      )
    end
    subscription = customer.subscriptions.first

    travel_to time_0 + 15.days do
      ingest_event(subscription, billable_metric, 1000000)
      expect(Invoice.count).to eq(1)
      expect(Invoice.last.total_amount_cents).to eq(20000)
    end

    travel_to time_0 + 17.days do
      terminate_subscription(subscription)
      expect(Invoice.count).to eq(2)
      termination_invoice = subscription.invoices.order(:created_at).last
      expect(termination_invoice.total_amount_cents).to eq(1800)
      expect(termination_invoice.fees_amount_cents).to eq(21800)
      expect(termination_invoice.progressive_billing_credit_amount_cents).to eq(20000)
    end
  end

  it "generates an invoice in the middle of the month and upgrades the subscription before the end of the month" do
    time_0 = DateTime.new(2022, 12, 1)
    travel_to time_0 do
      create_subscription(
        {
          external_customer_id: customer.external_id,
          external_id: customer.external_id,
          plan_code: plan.code
        }
      )
    end
    subscription = customer.subscriptions.first

    travel_to time_0 + 15.days do
      ingest_event(subscription, billable_metric, 1000000)
      expect(Invoice.count).to eq(1)
      expect(Invoice.last.total_amount_cents).to eq(20000)
    end

    travel_to time_0 + 17.days do
      create_subscription(
        {
          external_customer_id: customer.external_id,
          external_id: customer.external_id,
          plan_code: upgrade_plan.code
        }
      )
      expect(Invoice.count).to eq(2)
      termination_invoice = subscription.invoices.order(:created_at).last
      expect(termination_invoice.total_amount_cents).to eq(1700)
      expect(termination_invoice.fees_amount_cents).to eq(21700)
      expect(termination_invoice.progressive_billing_credit_amount_cents).to eq(20000)
    end
  end

  it "generates an invoice during the grace period and finalizes it at the end of the next month" do
    billing_entity.update!(invoice_grace_period: 30)
    time_0 = DateTime.new(2022, 12, 1)
    travel_to time_0 do
      create_subscription(
        {
          external_customer_id: customer.external_id,
          external_id: customer.external_id,
          plan_code: plan.code
        }
      )
    end
    subscription = customer.subscriptions.first

    travel_to time_0 + 1.month + 2.hours do
      perform_billing
      expect(Invoice.count).to eq(1)
      subscription_invoice_1 = subscription.invoices.first
      expect(subscription_invoice_1.total_amount_cents).to eq(31_00)
      expect(subscription_invoice_1.progressive_billing_credit_amount_cents).to eq(0)
      expect(subscription_invoice_1.status).to eq("draft")
    end

    travel_to time_0 + 1.month + 15.days do
      ingest_event(subscription, billable_metric, 3000000)
      expect(Invoice.count).to eq(2)
      progressive_invoice = subscription.invoices.order(:created_at).last
      expect(progressive_invoice.total_amount_cents).to eq(60000)
    end

    travel_to time_0 + 2.months do
      perform_finalize_refresh
      perform_billing
      expect(Invoice.count).to eq(3)
      expect(CreditNote.count).to eq(0)
      subscription_invoice_1 = subscription.invoices.order(:created_at).subscription.first
      expect(subscription_invoice_1.total_amount_cents).to eq(31_00)
      expect(subscription_invoice_1.progressive_billing_credit_amount_cents).to eq(0)
      expect(subscription_invoice_1.status).to eq("finalized")
      expect(subscription_invoice_1.fees_amount_cents).to eq(31_00)

      subscription_invoice_2 = subscription.invoices.order(:created_at).subscription.last
      expect(subscription_invoice_2.total_amount_cents).to eq(3100)
      expect(subscription_invoice_2.progressive_billing_credit_amount_cents).to eq(60000)
      expect(subscription_invoice_2.status).to eq("draft")
      expect(subscription_invoice_2.fees_amount_cents).to eq(631_00)
    end
  end

  it "generates invoices for multiple usage thresholds within the same billing period" do
    usage_threshold2
    time_0 = DateTime.new(2022, 12, 1)
    travel_to time_0 do
      create_subscription(
        {
          external_customer_id: customer.external_id,
          external_id: customer.external_id,
          plan_code: plan.code
        }
      )
    end
    subscription = customer.subscriptions.first

    travel_to time_0 + 15.days do
      ingest_event(subscription, billable_metric, 1000000)
      expect(Invoice.count).to eq(1)
      expect(subscription.invoices.order(:created_at).last.total_amount_cents).to eq(20000)
    end

    travel_to time_0 + 20.days do
      ingest_event(subscription, billable_metric, 1000000)
      expect(Invoice.count).to eq(1)
    end

    travel_to time_0 + 25.days do
      ingest_event(subscription, billable_metric, 1000000)
      expect(Invoice.count).to eq(2)
      expect(subscription.invoices.order(:created_at).last.total_amount_cents).to eq(40000)
    end

    travel_to time_0 + 1.month do
      perform_billing
      expect(Invoice.count).to eq(3)
      subscription_invoice = subscription.invoices.subscription.last
      expect(subscription_invoice.total_amount_cents).to eq(31_00)
      expect(subscription_invoice.progressive_billing_credit_amount_cents).to eq(60000)
    end
  end

  it "generates only the final invoice at the end of the month" do
    time_0 = Time.current.beginning_of_month
    travel_to time_0 do
      create_subscription(
        {
          external_customer_id: customer.external_id,
          external_id: customer.external_id,
          plan_code: plan.code
        }
      )
    end
    subscription = customer.subscriptions.first

    travel_to time_0 + 1.month do
      perform_billing
      expect(Invoice.count).to eq(1)
      expect(subscription.invoices.subscription.first.total_amount_cents).to eq(31_00)
    end
  end

  it "generates progressive billing invoices only once when not recurring" do
    time_0 = DateTime.new(2022, 12, 1)
    travel_to time_0 do
      create_subscription(
        {
          external_customer_id: customer.external_id,
          external_id: customer.external_id,
          plan_code: plan.code
        }
      )
    end
    subscription = customer.subscriptions.first

    # First billing period
    travel_to time_0 + 15.days do
      ingest_event(subscription, billable_metric, 1000000)
      expect(Invoice.count).to eq(1)
      expect(subscription.invoices.order(:created_at).last.total_amount_cents).to eq(20000)
    end

    travel_to time_0 + 1.month do
      perform_billing
      expect(Invoice.count).to eq(2)
      expect(subscription.invoices.order(:created_at).last.total_amount_cents).to eq(31_00)
      expect(subscription.invoices.order(:created_at).last.fees_amount_cents).to eq(31_00 + 20000)
    end

    # Second billing period
    travel_to time_0 + 1.month + 15.days do
      ingest_event(subscription, billable_metric, 2000000)
      expect(Invoice.count).to eq(2)
    end

    travel_to time_0 + 2.months do
      perform_billing
      expect(Invoice.count).to eq(3)
      expect(subscription.invoices.order(:created_at).last.total_amount_cents).to eq(431_00)
    end

    # Third billing period
    travel_to time_0 + 2.months + 15.days do
      ingest_event(subscription, billable_metric, 3000000)
      expect(Invoice.count).to eq(3)
    end

    travel_to time_0 + 3.months do
      perform_billing
      expect(Invoice.count).to eq(4)
      expect(subscription.invoices.order(:created_at).last.total_amount_cents).to eq(631_00)
    end
  end

  it "generates correct invoices when there is a combination of single thresholds and recurring" do
    usage_threshold.update(amount_cents: 200)
    create(:usage_threshold, plan: plan, amount_cents: 500)
    create(:usage_threshold, plan: plan, amount_cents: 700)
    create(:usage_threshold, plan: plan, amount_cents: 1000, recurring: true)
    date_0 = DateTime.new(2022, 12, 1)
    travel_to date_0 do
      create_subscription(
        {
          external_customer_id: customer.external_id,
          external_id: customer.external_id,
          plan_code: plan.code
        }
      )
    end
    subscription = customer.subscriptions.first

    # First billing period
    travel_to date_0 + 5.days do
      ingest_event(subscription, billable_metric, 11000)
      expect(Invoice.count).to eq(1)
      expect(subscription.invoices.order(:created_at).last.total_amount_cents).to eq(220)
    end

    travel_to date_0 + 10.days do
      ingest_event(subscription, billable_metric, 11000)
      expect(Invoice.count).to eq(1)
    end

    travel_to date_0 + 15.days do
      ingest_event(subscription, billable_metric, 11000)
      expect(Invoice.count).to eq(2)
      expect(subscription.invoices.order(:created_at).last.total_amount_cents).to eq(440)
    end

    travel_to date_0 + 20.days do
      ingest_event(subscription, billable_metric, 11000)
      expect(Invoice.count).to eq(3)
      expect(subscription.invoices.order(:created_at).last.total_amount_cents).to eq(220)
    end

    travel_to date_0 + 25.days do
      ingest_event(subscription, billable_metric, 110000)
      expect(Invoice.count).to eq(4)
      expect(subscription.invoices.order(:created_at).last.total_amount_cents).to eq(2200)
    end

    travel_to date_0 + 27.days do
      ingest_event(subscription, billable_metric, 110000)
      expect(Invoice.count).to eq(5)
      expect(subscription.invoices.order(:created_at).last.total_amount_cents).to eq(2200)
    end

    # second billing period
    travel_to date_0 + 1.month do
      perform_billing
      expect(Invoice.count).to eq(6)
      expect(subscription.invoices.order(:created_at).last.total_amount_cents).to eq(3100)
      expect(subscription.invoices.order(:created_at).last.progressive_billing_credit_amount_cents).to eq(5280)
    end

    travel_to date_0 + 1.month + 5.days do
      ingest_event(subscription, billable_metric, 110000)
      expect(Invoice.count).to eq(7)
      expect(subscription.invoices.order(:created_at).last.total_amount_cents).to eq(2200)
    end
  end

  context "when the charge filters are recreated with the same values after a progressive billing invoice" do
    let(:billing_entity) { organization.default_billing_entity }
    let(:plan) { create(:plan, organization:, interval: "monthly", amount_cents: 0, pay_in_advance: false) }
    let(:billable_metric_filter) { create(:billable_metric_filter, billable_metric:, key: "region", values: %w[eu us]) }
    let(:charge) { create(:standard_charge, plan:, billable_metric:, properties: {"amount" => "1"}) }
    let(:charge_filter) { create(:charge_filter, charge:, properties: {"amount" => "1"}) }
    let(:usage_threshold) { create(:usage_threshold, plan:, amount_cents: 30_00) }

    let(:charge_params) do
      {id: charge.id, billable_metric_id: billable_metric.id, charge_model: "standard", properties: {amount: "1"}}
    end

    before do
      create(:charge_filter_value, charge_filter:, billable_metric_filter:, values: ["eu"])
      create_tax({name: "VAT", code: "vat_20", rate: 20.0, applied_to_organization: true})
    end

    def ingest_eu_usage(subscription, units)
      create_event({
        code: billable_metric.code,
        external_subscription_id: subscription.external_id,
        properties: {"total" => units, "region" => "eu"}
      })
      perform_usage_update
    end

    it "applies the progressive billing credit on the fee of the recreated filter before taxes" do
      time_0 = DateTime.new(2022, 12, 1)
      travel_to(time_0) do
        create_subscription({external_customer_id: customer.external_id, external_id: customer.external_id, plan_code: plan.code})
      end
      subscription = customer.subscriptions.sole

      travel_to(time_0 + 5.days) { ingest_eu_usage(subscription, 30) }
      progressive_billing_invoice = subscription.invoices.progressive_billing.sole
      expect(progressive_billing_invoice).to have_attributes(fees_amount_cents: 30_00, taxes_amount_cents: 6_00)

      travel_to(time_0 + 10.days) do
        update_plan(plan, {charges: [charge_params.merge(filters: [])]})
        update_plan(plan, {
          charges: [charge_params.merge(filters: [{properties: {amount: "1"}, values: {region: ["eu"]}}])]
        })
      end
      recreated_filter = charge.reload.filters.sole
      expect(recreated_filter.id).not_to eq(charge_filter.id)
      expect(recreated_filter.to_h).to eq("region" => ["eu"])

      travel_to(time_0 + 15.days) { ingest_eu_usage(subscription, 10) }
      travel_to(time_0 + 1.month) { perform_billing }

      invoice = subscription.invoices.subscription.sole
      expect(invoice).to have_attributes(
        fees_amount_cents: 40_00, # 30 + 10 units at 1.00 on the region=eu filter
        progressive_billing_credit_amount_cents: 30_00, # fees of the progressive billing invoice
        sub_total_excluding_taxes_amount_cents: 10_00, # 40.00 - 30.00
        taxes_amount_cents: 2_00, # 20% of 10.00
        credit_notes_amount_cents: 0,
        total_amount_cents: 12_00 # 10.00 + 2.00
      )
      filter_fee = invoice.fees.charge.find_by(charge_filter_id: recreated_filter.id)
      expect(filter_fee).to have_attributes(
        amount_cents: 40_00, progressive_billing_credit_amount_cents: 30_00, precise_coupons_amount_cents: 30_00
      )
      expect(progressive_billing_invoice.credit_notes).to be_empty
    end

    it "applies the progressive billing credit on the fee of the recreated filter of the next threshold invoice" do
      create(:usage_threshold, plan:, amount_cents: 50_00)

      time_0 = DateTime.new(2022, 12, 1)
      travel_to(time_0) do
        create_subscription({external_customer_id: customer.external_id, external_id: customer.external_id, plan_code: plan.code})
      end
      subscription = customer.subscriptions.sole

      travel_to(time_0 + 5.days) { ingest_eu_usage(subscription, 30) }
      first_invoice = subscription.invoices.progressive_billing.sole
      expect(first_invoice).to have_attributes(fees_amount_cents: 30_00, taxes_amount_cents: 6_00)

      travel_to(time_0 + 10.days) do
        update_plan(plan, {charges: [charge_params.merge(filters: [])]})
        update_plan(plan, {
          charges: [charge_params.merge(filters: [{properties: {amount: "1"}, values: {region: ["eu"]}}])]
        })
      end
      recreated_filter = charge.reload.filters.sole
      expect(recreated_filter.id).not_to eq(charge_filter.id)

      travel_to(time_0 + 15.days) { ingest_eu_usage(subscription, 25) }

      second_invoice = subscription.invoices.progressive_billing.where.not(id: first_invoice.id).sole
      expect(second_invoice).to have_attributes(
        fees_amount_cents: 55_00, # 30 + 25 units at 1.00 on the region=eu filter, crossing the 50.00 threshold
        progressive_billing_credit_amount_cents: 30_00, # fees of the first progressive billing invoice
        sub_total_excluding_taxes_amount_cents: 25_00, # 55.00 - 30.00
        taxes_amount_cents: 5_00, # 20% of 25.00
        total_amount_cents: 30_00 # 25.00 + 5.00
      )
      filter_fee = second_invoice.fees.charge.find_by(charge_filter_id: recreated_filter.id)
      expect(filter_fee).to have_attributes(
        amount_cents: 55_00, progressive_billing_credit_amount_cents: 30_00, precise_coupons_amount_cents: 30_00
      )
      expect(first_invoice.credit_notes).to be_empty
    end
  end

  shared_context "with a 50% coupon and a 20% tax" do
    let(:billing_entity) { organization.default_billing_entity }
    let(:plan) { create(:plan, organization:, interval: "monthly", amount_cents: 0, pay_in_advance: false) }
    let(:charge) { create(:standard_charge, plan:, billable_metric:, properties: {"amount" => "1"}) }
    let(:usage_threshold) { create(:usage_threshold, plan:, amount_cents: 50_00) }

    before do
      create_tax({name: "VAT", code: "vat_20", rate: 20.0, applied_to_organization: true})
      create_coupon({
        name: "Coupon", code: "coupon_50", coupon_type: "percentage", percentage_rate: 50,
        frequency: "forever", expiration: "no_expiration", reusable: false,
        applies_to: coupon_applies_to
      }.compact)
      apply_coupon({external_customer_id: customer.external_id, coupon_code: "coupon_50"})
    end
  end

  shared_examples "a subscription invoice taxed after the progressive billing credit and the coupon" do
    include_context "with a 50% coupon and a 20% tax"

    it "taxes the subscription invoice after the progressive billing credit and the coupon" do
      time_0 = DateTime.new(2022, 12, 1)
      travel_to(time_0) do
        create_subscription({external_customer_id: customer.external_id, external_id: customer.external_id, plan_code: plan.code})
      end
      subscription = customer.subscriptions.sole

      travel_to(time_0 + 5.days) { ingest_event(subscription, billable_metric, 60) }
      expect(subscription.invoices.progressive_billing.sole).to have_attributes(fees_amount_cents: 60_00)

      travel_to(time_0 + 15.days) { ingest_event(subscription, billable_metric, 40) }
      travel_to(time_0 + 1.month) { perform_billing }

      invoice = subscription.invoices.subscription.sole
      expect(invoice).to have_attributes(
        fees_amount_cents: 100_00, # 60 + 40 units at 1.00
        progressive_billing_credit_amount_cents: 60_00, # fees of the progressive billing invoice
        coupons_amount_cents: 20_00, # 50% of (100.00 - 60.00)
        sub_total_excluding_taxes_amount_cents: 20_00, # 100.00 - 60.00 - 20.00
        taxes_amount_cents: 4_00, # 20% of 20.00
        total_amount_cents: 24_00 # 20.00 + 4.00
      )
      charge_fee = invoice.fees.charge.sole
      expect(charge_fee).to have_attributes(
        amount_cents: 100_00,
        progressive_billing_credit_amount_cents: 60_00,
        precise_coupons_amount_cents: 80_00, # 60.00 progressive billing credit + 20.00 coupon
        taxes_amount_cents: 4_00 # 20% of 20.00
      )
    end
  end

  shared_examples "a progressive billing invoice taxed after the progressive billing credit and the coupon" do
    include_context "with a 50% coupon and a 20% tax"

    let(:usage_threshold2) { create(:usage_threshold, plan:, amount_cents: 80_00) }

    before { usage_threshold2 }

    it "taxes the next progressive billing invoice after the progressive billing credit and the coupon" do
      time_0 = DateTime.new(2022, 12, 1)
      travel_to(time_0) do
        create_subscription({external_customer_id: customer.external_id, external_id: customer.external_id, plan_code: plan.code})
      end
      subscription = customer.subscriptions.sole

      travel_to(time_0 + 5.days) { ingest_event(subscription, billable_metric, 60) }
      first_invoice = subscription.invoices.progressive_billing.sole
      expect(first_invoice).to have_attributes(
        fees_amount_cents: 60_00, # 60 units at 1.00, crossing the 50.00 threshold
        progressive_billing_credit_amount_cents: 0, # no earlier progressive billing invoice
        coupons_amount_cents: 30_00, # 50% of 60.00
        taxes_amount_cents: 6_00, # 20% of 30.00
        total_amount_cents: 36_00 # 30.00 + 6.00
      )

      travel_to(time_0 + 15.days) { ingest_event(subscription, billable_metric, 40) }

      second_invoice = subscription.invoices.progressive_billing.where.not(id: first_invoice.id).sole
      expect(second_invoice).to have_attributes(
        fees_amount_cents: 100_00, # 60 + 40 units at 1.00, crossing the 80.00 threshold
        progressive_billing_credit_amount_cents: 60_00, # fees of the first progressive billing invoice
        coupons_amount_cents: 20_00, # 50% of (100.00 - 60.00)
        sub_total_excluding_taxes_amount_cents: 20_00, # 100.00 - 60.00 - 20.00
        taxes_amount_cents: 4_00, # 20% of 20.00
        total_amount_cents: 24_00 # 20.00 + 4.00
      )
      charge_fee = second_invoice.fees.charge.sole
      expect(charge_fee).to have_attributes(
        amount_cents: 100_00,
        progressive_billing_credit_amount_cents: 60_00,
        precise_coupons_amount_cents: 80_00, # 60.00 progressive billing credit + 20.00 coupon
        taxes_amount_cents: 4_00 # 20% of 20.00
      )
    end
  end

  context "with a percentage coupon limited to the charge fee type and a tax" do
    let(:coupon_applies_to) { {fee_types: ["charge"]} }

    it_behaves_like "a subscription invoice taxed after the progressive billing credit and the coupon"
    it_behaves_like "a progressive billing invoice taxed after the progressive billing credit and the coupon"
  end

  context "with a percentage coupon limited to the billable metric and a tax" do
    let(:coupon_applies_to) { {billable_metric_codes: [billable_metric.code]} }

    it_behaves_like "a subscription invoice taxed after the progressive billing credit and the coupon"
    it_behaves_like "a progressive billing invoice taxed after the progressive billing credit and the coupon"
  end

  context "with a percentage coupon limited to the plan and a tax" do
    let(:coupon_applies_to) { {plan_codes: [plan.code]} }

    it_behaves_like "a subscription invoice taxed after the progressive billing credit and the coupon"
    it_behaves_like "a progressive billing invoice taxed after the progressive billing credit and the coupon"
  end

  context "with an unlimited percentage coupon and a tax" do
    let(:coupon_applies_to) { nil }

    it_behaves_like "a subscription invoice taxed after the progressive billing credit and the coupon"
  end
end
