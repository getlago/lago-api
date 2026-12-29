# frozen_string_literal: true

require "rails_helper"

# transaction: false because the preview computes charge fees in threads, whose connections do not see an open test transaction.
describe "Invoice Preview Matches Billing Scenarios", :premium, transaction: false do
  let(:organization) { create(:organization, webhook_url: nil, email_settings: [], premium_integrations: ["preview"]) }
  let(:customer) { create(:customer, organization:) }
  let(:tax) { create(:tax, :applied_to_billing_entity, organization:, rate: 20) }
  let(:plan) { create(:plan, organization:, amount_cents: 10_000) }
  let(:billable_metric) { create(:sum_billable_metric, organization:) }
  let(:charge) { create(:standard_charge, plan:, billable_metric:, properties: {amount: "1"}) }
  let(:subscription) do
    create(
      :subscription,
      customer:,
      plan:,
      billing_time: :calendar,
      started_at: Time.zone.parse("2026-03-01T00:00:00"),
      subscription_at: Time.zone.parse("2026-03-01T00:00:00"),
      activated_at: Time.zone.parse("2026-03-01T00:00:00")
    )
  end
  let(:event) do
    create(
      :event,
      organization:,
      customer:,
      subscription:,
      code: billable_metric.code,
      timestamp: Time.zone.parse("2026-03-02T10:00:00"),
      properties: {billable_metric.field_name => 25}
    )
  end
  let(:applied_coupon) do
    create(
      :applied_coupon,
      customer:,
      coupon: create(:coupon, organization:, amount_cents: 1_000),
      amount_cents: 1_000,
      amount_currency: "EUR"
    )
  end
  let(:credit_note) do
    create(
      :credit_note,
      customer:,
      invoice: create(:invoice, organization:, customer:, invoice_type: :one_off),
      total_amount_cents: 2_000,
      credit_amount_cents: 2_000,
      balance_amount_cents: 2_000,
      taxes_amount_cents: 0
    )
  end
  let(:wallet) { create(:wallet, :with_inbound_transaction, customer:, balance_cents: 3_000, credits_balance: 30) }

  before do
    travel_to(Time.zone.parse("2026-03-01T00:00:00")) do
      tax
      charge
      subscription
      event
    end
  end

  def comparable_amounts(invoice)
    keys = %i[fees_amount_cents coupons_amount_cents sub_total_excluding_taxes_amount_cents
      taxes_amount_cents sub_total_including_taxes_amount_cents credit_notes_amount_cents
      prepaid_credit_amount_cents total_amount_cents]

    if invoice.is_a?(Invoice)
      totals = keys.index_with { invoice.public_send(it) }
      fees = invoice.fees.map { [it.fee_type, it.amount_cents, it.taxes_amount_cents, it.units] }
    else
      totals = invoice.slice(*keys)
      fees = invoice[:fees].map { [it[:item][:type], it[:amount_cents], it[:taxes_amount_cents], BigDecimal(it[:units].to_s)] }
    end

    {totals:, fees: fees.sort}
  end

  def preview_invoice
    travel_to(Time.zone.parse("2026-03-31T12:00:00")) do
      post_with_token(
        organization,
        "/api/v1/invoices/preview",
        {
          customer: {external_id: customer.external_id},
          subscriptions: {external_ids: [subscription.external_id]}
        }
      )

      expect(response).to have_http_status(:success)
      json[:invoice]
    end
  end

  def bill_invoice
    travel_to(Time.zone.parse("2026-04-01T01:00:00")) { perform_billing }

    customer.invoices.subscription.sole
  end

  def record_counts
    [Invoice.count, Credit.count, WalletTransaction.count, Fee.count, InvoiceSubscription.count, Invoice::AppliedTax.count]
  end

  def comparable_dates(invoice)
    if invoice.is_a?(Invoice)
      [invoice.issuing_date.iso8601, invoice.payment_due_date.iso8601]
    else
      invoice.values_at(:issuing_date, :payment_due_date)
    end
  end

  context "with a plan and a usage charge" do
    it "bills the previewed amounts" do
      counts = record_counts
      preview = preview_invoice

      expect(record_counts).to eq(counts)

      invoice = bill_invoice

      expect(comparable_amounts(preview)).to eq(comparable_amounts(invoice))
      expect(comparable_amounts(invoice)).to eq(
        totals: {
          fees_amount_cents: 12_500, # 10_000 subscription + 25 units * 100
          coupons_amount_cents: 0,
          sub_total_excluding_taxes_amount_cents: 12_500, # 12_500 - 0
          taxes_amount_cents: 2_500, # 12_500 * 20%
          sub_total_including_taxes_amount_cents: 15_000, # 12_500 + 2_500
          credit_notes_amount_cents: 0,
          prepaid_credit_amount_cents: 0,
          total_amount_cents: 15_000 # 12_500 fees + 2_500 taxes
        },
        fees: [
          ["charge", 2_500, 500, 25], # 25 units * 100, taxed 20%
          ["subscription", 10_000, 2_000, 1] # 31 days of 31, taxed 20%
        ]
      )
      expect(invoice).to be_finalized
    end
  end

  context "with a coupon" do
    before do
      travel_to(Time.zone.parse("2026-03-01T00:00:00")) do
        applied_coupon
      end
    end

    it "bills the previewed amounts" do
      counts = record_counts
      preview = preview_invoice

      expect(record_counts).to eq(counts)
      expect(applied_coupon.reload).to be_active

      invoice = bill_invoice

      expect(comparable_amounts(preview)).to eq(comparable_amounts(invoice))
      expect(comparable_amounts(invoice)).to eq(
        totals: {
          fees_amount_cents: 12_500, # 10_000 subscription + 25 units * 100
          coupons_amount_cents: 1_000, # fixed coupon
          sub_total_excluding_taxes_amount_cents: 11_500, # 12_500 - 1_000
          taxes_amount_cents: 2_300, # 11_500 * 20%
          sub_total_including_taxes_amount_cents: 13_800, # 11_500 + 2_300
          credit_notes_amount_cents: 0,
          prepaid_credit_amount_cents: 0,
          total_amount_cents: 13_800 # 11_500 after coupon + 2_300 taxes
        },
        fees: [
          ["charge", 2_500, 460, 25], # 25 units * 100, taxes (2_500 - 200 coupon share) * 20%
          ["subscription", 10_000, 1_840, 1] # 31 days of 31, taxes (10_000 - 800 coupon share) * 20%
        ]
      )
      expect(invoice).to be_finalized
    end
  end

  # Current behaviour, not a contract: the preview ignores a coupon limited to a billable metric.
  context "with a coupon limited to a billable metric" do
    before do
      travel_to(Time.zone.parse("2026-03-01T00:00:00")) do
        coupon = create(:coupon, organization:, amount_cents: 1_000, limited_billable_metrics: true)
        create(:coupon_billable_metric, coupon:, billable_metric:)
        create(:applied_coupon, customer:, coupon:, amount_cents: 1_000)
      end
    end

    it "applies the coupon on the billed invoice only" do
      preview = preview_invoice
      invoice = bill_invoice

      expect(comparable_amounts(preview)).to eq(
        totals: {
          fees_amount_cents: 12_500, # 10_000 subscription + 25 units * 100
          coupons_amount_cents: 0, # coupon ignored
          sub_total_excluding_taxes_amount_cents: 12_500, # 12_500 - 0
          taxes_amount_cents: 2_500, # 12_500 * 20%
          sub_total_including_taxes_amount_cents: 15_000, # 12_500 + 2_500
          credit_notes_amount_cents: 0,
          prepaid_credit_amount_cents: 0,
          total_amount_cents: 15_000 # 12_500 fees + 2_500 taxes
        },
        fees: [
          ["charge", 2_500, 500, 25], # 25 units * 100, taxed 20%
          ["subscription", 10_000, 2_000, 1] # 31 days of 31, taxed 20%
        ]
      )
      expect(comparable_amounts(invoice)).to eq(
        totals: {
          fees_amount_cents: 12_500, # 10_000 subscription + 25 units * 100
          coupons_amount_cents: 1_000, # fixed coupon
          sub_total_excluding_taxes_amount_cents: 11_500, # 12_500 - 1_000
          taxes_amount_cents: 2_300, # 11_500 * 20%
          sub_total_including_taxes_amount_cents: 13_800, # 11_500 + 2_300
          credit_notes_amount_cents: 0,
          prepaid_credit_amount_cents: 0,
          total_amount_cents: 13_800 # 11_500 after coupon + 2_300 taxes
        },
        fees: [
          ["charge", 2_500, 300, 25], # 25 units * 100, taxes (2_500 - 1_000 whole coupon) * 20%
          ["subscription", 10_000, 2_000, 1] # 31 days of 31, no coupon share, taxed 20%
        ]
      )
    end
  end

  # Current behaviour, not a contract: the base of the second coupon is the gross fees in the preview, and the fees
  # after the first coupon on the invoice.
  context "with a percentage coupon after another coupon, both limited to the plan" do
    before do
      travel_to(Time.zone.parse("2026-03-01T00:00:00")) do
        coupon = create(:coupon, organization:, amount_cents: 1_000, limited_plans: true)
        create(:coupon_plan, coupon:, plan:)
        create(:applied_coupon, customer:, coupon:, amount_cents: 1_000)
      end

      # Coupons with the same kind of limit apply by creation date, so the second one is created later.
      travel_to(Time.zone.parse("2026-03-02T00:00:00")) do
        coupon = create(
          :coupon,
          organization:,
          coupon_type: "percentage",
          percentage_rate: 10,
          amount_cents: nil,
          amount_currency: nil,
          limited_plans: true
        )
        create(:coupon_plan, coupon:, plan:)
        create(:applied_coupon, customer:, coupon:, percentage_rate: 10, amount_cents: nil, amount_currency: nil)
      end
    end

    it "previews a larger discount than the billed one" do
      preview = preview_invoice
      invoice = bill_invoice

      expect(comparable_amounts(preview)).to eq(
        totals: {
          fees_amount_cents: 12_500, # 10_000 subscription + 25 units * 100
          coupons_amount_cents: 2_250, # 1_000 + 12_500 gross fees * 10%
          sub_total_excluding_taxes_amount_cents: 10_250, # 12_500 - 2_250
          # From the fees, not 10_250 * 20%. The second coupon is 1_250, but each fee takes its share on its amount net of
          # the first coupon: 1_250 * (12_500 - 1_000) / 12_500 = 1_150 is deducted from the fees.
          taxes_amount_cents: 2_070, # (12_500 - 1_000 - 1_150) * 20%
          sub_total_including_taxes_amount_cents: 12_320, # 10_250 + 2_070
          credit_notes_amount_cents: 0,
          prepaid_credit_amount_cents: 0,
          total_amount_cents: 12_320 # 10_250 after coupons + 2_070 taxes
        },
        fees: [
          # coupon shares: first 1_000 * 2_500 / 12_500 = 200, second 1_250 * (2_500 - 200) / 12_500 = 230
          ["charge", 2_500, 414, 25], # 25 units * 100, taxes (2_500 - 200 - 230) * 20%
          # coupon shares: first 1_000 * 10_000 / 12_500 = 800, second 1_250 * (10_000 - 800) / 12_500 = 920
          ["subscription", 10_000, 1_656, 1] # 31 days of 31, taxes (10_000 - 800 - 920) * 20%
        ]
      )
      expect(comparable_amounts(invoice)).to eq(
        totals: {
          fees_amount_cents: 12_500, # 10_000 subscription + 25 units * 100
          coupons_amount_cents: 2_150, # 1_000 + (12_500 - 1_000) * 10%
          sub_total_excluding_taxes_amount_cents: 10_350, # 12_500 - 2_150
          taxes_amount_cents: 2_070, # 10_350 * 20%
          sub_total_including_taxes_amount_cents: 12_420, # 10_350 + 2_070
          credit_notes_amount_cents: 0,
          prepaid_credit_amount_cents: 0,
          total_amount_cents: 12_420 # 10_350 after coupons + 2_070 taxes
        },
        fees: [
          # coupon shares: first 1_000 * 2_500 / 12_500 = 200, second 1_150 * (2_500 - 200) / 11_500 = 230
          ["charge", 2_500, 414, 25], # 25 units * 100, taxes (2_500 - 200 - 230) * 20%
          # coupon shares: first 1_000 * 10_000 / 12_500 = 800, second 1_150 * (10_000 - 800) / 11_500 = 920
          ["subscription", 10_000, 1_656, 1] # 31 days of 31, taxes (10_000 - 800 - 920) * 20%
        ]
      )
    end
  end

  context "with fixed charges paid in advance and in arrears" do
    let(:advance_fixed_charge) do
      create(
        :fixed_charge,
        :pay_in_advance,
        organization:,
        plan:,
        add_on: create(:add_on, organization:),
        units: 3,
        properties: {amount: "10"}
      )
    end
    let(:arrears_fixed_charge) do
      create(
        :fixed_charge,
        organization:,
        plan:,
        add_on: create(:add_on, organization:),
        units: 2,
        properties: {amount: "7"}
      )
    end
    # Created through the API, which emits the fixed charge units and bills the first invoice on 1 March.
    let(:subscription) do
      advance_fixed_charge
      arrears_fixed_charge

      create_subscription(
        {
          external_customer_id: customer.external_id,
          external_id: "sub_fixed_charges",
          plan_code: plan.code,
          billing_time: "calendar"
        },
        as: :model
      )
    end
    let(:billed_amounts) do
      {
        totals: {
          fees_amount_cents: 16_900, # 10_000 subscription + 2_500 charge + 1_400 and 3_000 fixed charges
          coupons_amount_cents: 0,
          sub_total_excluding_taxes_amount_cents: 16_900, # 16_900 - 0
          taxes_amount_cents: 3_380, # 16_900 * 20%
          sub_total_including_taxes_amount_cents: 20_280, # 16_900 + 3_380
          credit_notes_amount_cents: 0,
          prepaid_credit_amount_cents: 0,
          total_amount_cents: 20_280 # 16_900 fees + 3_380 taxes
        },
        fees: [
          ["charge", 2_500, 500, 25], # 25 units * 100, taxed 20%
          ["fixed_charge", 1_400, 280, 2], # March, 2 units * 700, taxed 20%
          ["fixed_charge", 3_000, 600, 3], # April, 3 units * 1_000, taxed 20%
          ["subscription", 10_000, 2_000, 1] # full month, taxed 20%
        ]
      }
    end

    def bill_invoice
      travel_to(Time.zone.parse("2026-04-01T01:00:00")) { perform_billing }

      expect(customer.invoices.subscription.count).to eq(2)
      customer.invoices.subscription.order(:created_at).last
    end

    it "bills the previewed amounts and dates" do
      preview = preview_invoice
      invoice = bill_invoice

      expect(comparable_amounts(preview)).to eq(comparable_amounts(invoice))
      expect(comparable_amounts(invoice)).to eq(billed_amounts)
      expect(comparable_dates(preview)).to eq(comparable_dates(invoice))
      expect(comparable_dates(invoice)).to eq(["2026-04-01", "2026-04-01"])
    end

    # Current behaviour, not a contract: after the starting invoice of a plan paid in advance, the preview leaves out
    # the fixed charges paid in arrears.
    context "when the plan is paid in advance" do
      let(:plan) { create(:plan, :pay_in_advance, organization:, amount_cents: 10_000) }

      it "bills the fixed charge paid in arrears that the preview leaves out" do
        preview = preview_invoice
        invoice = bill_invoice
        starting_invoice = customer.invoices.subscription.order(:created_at).first

        expect(comparable_amounts(starting_invoice)).to eq(
          totals: {
            fees_amount_cents: 13_000, # 10_000 subscription + 3_000 fixed charge
            coupons_amount_cents: 0,
            sub_total_excluding_taxes_amount_cents: 13_000, # 13_000 - 0
            taxes_amount_cents: 2_600, # 13_000 * 20%
            sub_total_including_taxes_amount_cents: 15_600, # 13_000 + 2_600
            credit_notes_amount_cents: 0,
            prepaid_credit_amount_cents: 0,
            total_amount_cents: 15_600 # 13_000 fees + 2_600 taxes
          },
          fees: [
            ["fixed_charge", 3_000, 600, 3], # March, 3 units * 1_000, taxed 20%, no fixed charge paid in arrears
            ["subscription", 10_000, 2_000, 1] # full month, taxed 20%
          ]
        )
        expect(comparable_amounts(preview)).to eq(
          totals: {
            fees_amount_cents: 15_500, # 10_000 subscription + 2_500 charge + 3_000 fixed charge
            coupons_amount_cents: 0,
            sub_total_excluding_taxes_amount_cents: 15_500, # 15_500 - 0
            taxes_amount_cents: 3_100, # 15_500 * 20%
            sub_total_including_taxes_amount_cents: 18_600, # 15_500 + 3_100
            credit_notes_amount_cents: 0,
            prepaid_credit_amount_cents: 0,
            total_amount_cents: 18_600 # 15_500 fees + 3_100 taxes
          },
          fees: [
            ["charge", 2_500, 500, 25], # 25 units * 100, taxed 20%
            ["fixed_charge", 3_000, 600, 3], # April, 3 units * 1_000, taxed 20%, no fixed charge paid in arrears
            ["subscription", 10_000, 2_000, 1] # full month, taxed 20%
          ]
        )
        expect(comparable_amounts(invoice)).to eq(billed_amounts)
      end
    end
  end

  # Current behaviour, not a contract: the preview does not deduct the usage already billed by progressive billing.
  context "with a progressive billing invoice in the period" do
    let(:organization) do
      create(:organization, webhook_url: nil, email_settings: [], premium_integrations: ["preview", "progressive_billing"])
    end

    before do
      travel_to(Time.zone.parse("2026-03-01T00:00:00")) { create(:usage_threshold, plan:, amount_cents: 4_000) }
      travel_to(Time.zone.parse("2026-03-10T00:00:00")) { ingest_event(subscription, billable_metric, 15) }
      travel_to(Time.zone.parse("2026-03-20T00:00:00")) { ingest_event(subscription, billable_metric, 10) }
    end

    it "deducts the progressive billing credit on the billed invoice only" do
      expect(customer.invoices.progressive_billing.sole.fees_amount_cents).to eq(4_000) # (25 + 15) units * 100

      preview = preview_invoice
      invoice = bill_invoice

      expect(preview[:progressive_billing_credit_amount_cents]).to eq(0)
      expect(comparable_amounts(preview)).to eq(
        totals: {
          fees_amount_cents: 15_000, # 10_000 subscription + (25 + 15 + 10) units * 100
          coupons_amount_cents: 0,
          sub_total_excluding_taxes_amount_cents: 15_000, # 15_000 - 0
          taxes_amount_cents: 3_000, # 15_000 * 20%
          sub_total_including_taxes_amount_cents: 18_000, # 15_000 + 3_000
          credit_notes_amount_cents: 0,
          prepaid_credit_amount_cents: 0,
          total_amount_cents: 18_000 # 15_000 fees + 3_000 taxes
        },
        fees: [
          ["charge", 5_000, 1_000, 50], # 50 units * 100, taxed 20%
          ["subscription", 10_000, 2_000, 1] # 31 days of 31, taxed 20%
        ]
      )
      expect(invoice.progressive_billing_credit_amount_cents).to eq(4_000)
      expect(comparable_amounts(invoice)).to eq(
        totals: {
          fees_amount_cents: 15_000, # 10_000 subscription + (25 + 15 + 10) units * 100
          coupons_amount_cents: 0,
          sub_total_excluding_taxes_amount_cents: 11_000, # 15_000 - 4_000 progressive billing credit
          taxes_amount_cents: 2_200, # 11_000 * 20%
          sub_total_including_taxes_amount_cents: 13_200, # 11_000 + 2_200
          credit_notes_amount_cents: 0,
          prepaid_credit_amount_cents: 0,
          total_amount_cents: 13_200 # 11_000 after credit + 2_200 taxes
        },
        fees: [
          ["charge", 5_000, 200, 50], # 50 units * 100, taxes (5_000 - 4_000 progressive billing credit) * 20%
          ["subscription", 10_000, 2_000, 1] # 31 days of 31, taxed 20%
        ]
      )
    end
  end

  # Current behaviour, not a contract: the preview uses the grace period of the billing entity of the customer, the
  # invoice uses the one of the subscription.
  context "with a subscription on another billing entity that has a grace period" do
    let(:billing_entity) do
      create(:billing_entity, organization:, invoice_grace_period: 3, payment_term: {term_type: "net", days: 30})
    end
    let(:subscription) do
      create(
        :subscription,
        customer:,
        plan:,
        billing_entity:,
        billing_time: :calendar,
        started_at: Time.zone.parse("2026-03-01T00:00:00"),
        subscription_at: Time.zone.parse("2026-03-01T00:00:00"),
        activated_at: Time.zone.parse("2026-03-01T00:00:00")
      )
    end

    it "previews earlier dates than the billed ones" do
      preview = preview_invoice
      invoice = bill_invoice

      expect(invoice).to be_draft
      expect(comparable_amounts(preview)).to eq(comparable_amounts(invoice))
      # Current behaviour, not a contract: the billing entity of the subscription has no tax, and the invoice carries the
      # 20% tax of the billing entity of the customer.
      expect(comparable_amounts(invoice)).to eq(
        totals: {
          fees_amount_cents: 12_500, # 10_000 subscription + 25 units * 100
          coupons_amount_cents: 0,
          sub_total_excluding_taxes_amount_cents: 12_500, # 12_500 - 0
          taxes_amount_cents: 2_500, # 12_500 * 20%
          sub_total_including_taxes_amount_cents: 15_000, # 12_500 + 2_500
          credit_notes_amount_cents: 0,
          prepaid_credit_amount_cents: 0,
          total_amount_cents: 15_000 # 12_500 fees + 2_500 taxes
        },
        fees: [
          ["charge", 2_500, 500, 25], # 25 units * 100, taxed 20%
          ["subscription", 10_000, 2_000, 1] # 31 days of 31, taxed 20%
        ]
      )
      expect(comparable_dates(preview)).to eq(["2026-04-01", "2026-05-01"]) # no grace period, then 30 days
      expect(comparable_dates(invoice)).to eq(["2026-04-04", "2026-05-04"]) # 3 days of grace period, then 30 days
    end
  end

  context "with a credit note" do
    before do
      travel_to(Time.zone.parse("2026-03-01T00:00:00")) do
        credit_note
      end
    end

    it "bills the previewed amounts" do
      counts = record_counts
      preview = preview_invoice

      expect(record_counts).to eq(counts)
      expect(credit_note.reload.balance_amount_cents).to eq(2_000)

      invoice = bill_invoice

      expect(comparable_amounts(preview)).to eq(comparable_amounts(invoice))
      expect(comparable_amounts(invoice)).to eq(
        totals: {
          fees_amount_cents: 12_500, # 10_000 subscription + 25 units * 100
          coupons_amount_cents: 0,
          sub_total_excluding_taxes_amount_cents: 12_500, # 12_500 - 0
          taxes_amount_cents: 2_500, # 12_500 * 20%
          sub_total_including_taxes_amount_cents: 15_000, # 12_500 + 2_500
          credit_notes_amount_cents: 2_000, # credit note balance
          prepaid_credit_amount_cents: 0,
          total_amount_cents: 13_000 # 15_000 - 2_000
        },
        fees: [
          ["charge", 2_500, 500, 25], # 25 units * 100, taxed 20%
          ["subscription", 10_000, 2_000, 1] # 31 days of 31, taxed 20%
        ]
      )
      expect(invoice).to be_finalized
    end
  end

  context "with a wallet" do
    before do
      travel_to(Time.zone.parse("2026-03-01T00:00:00")) do
        wallet
      end
    end

    it "bills the previewed amounts" do
      counts = record_counts
      preview = preview_invoice

      expect(record_counts).to eq(counts)
      expect(wallet.reload.balance_cents).to eq(3_000)

      invoice = bill_invoice

      expect(comparable_amounts(preview)).to eq(comparable_amounts(invoice))
      expect(comparable_amounts(invoice)).to eq(
        totals: {
          fees_amount_cents: 12_500, # 10_000 subscription + 25 units * 100
          coupons_amount_cents: 0,
          sub_total_excluding_taxes_amount_cents: 12_500, # 12_500 - 0
          taxes_amount_cents: 2_500, # 12_500 * 20%
          sub_total_including_taxes_amount_cents: 15_000, # 12_500 + 2_500
          credit_notes_amount_cents: 0,
          prepaid_credit_amount_cents: 3_000, # whole wallet balance
          total_amount_cents: 12_000 # 15_000 - 3_000
        },
        fees: [
          ["charge", 2_500, 500, 25], # 25 units * 100, taxed 20%
          ["subscription", 10_000, 2_000, 1] # 31 days of 31, taxed 20%
        ]
      )
      expect(invoice).to be_finalized
    end
  end

  context "with a coupon, a credit note and a wallet" do
    let(:wallet) { create(:wallet, :with_inbound_transaction, customer:, balance_cents: 20_000, credits_balance: 200) }

    before do
      travel_to(Time.zone.parse("2026-03-01T00:00:00")) do
        applied_coupon
        credit_note
        wallet
      end
    end

    it "bills the previewed amounts" do
      counts = record_counts
      preview = preview_invoice

      expect(record_counts).to eq(counts)
      expect(applied_coupon.reload).to be_active
      expect(wallet.reload.balance_cents).to eq(20_000)
      expect(credit_note.reload.balance_amount_cents).to eq(2_000)

      invoice = bill_invoice

      expect(comparable_amounts(preview)).to eq(comparable_amounts(invoice))
      expect(comparable_amounts(invoice)).to eq(
        totals: {
          fees_amount_cents: 12_500, # 10_000 subscription + 25 units * 100
          coupons_amount_cents: 1_000, # fixed coupon
          sub_total_excluding_taxes_amount_cents: 11_500, # 12_500 - 1_000
          taxes_amount_cents: 2_300, # 11_500 * 20%
          sub_total_including_taxes_amount_cents: 13_800, # 11_500 + 2_300
          credit_notes_amount_cents: 2_000, # credit note balance
          prepaid_credit_amount_cents: 11_800, # 13_800 - 2_000 credit note, below the wallet balance
          total_amount_cents: 0 # 13_800 - 2_000 - 11_800
        },
        fees: [
          ["charge", 2_500, 460, 25], # 25 units * 100, taxes (2_500 - 200 coupon share) * 20%
          ["subscription", 10_000, 1_840, 1] # 31 days of 31, taxes (10_000 - 800 coupon share) * 20%
        ]
      )
      expect(invoice).to be_finalized
    end
  end

  context "with amounts that leave fractions" do
    let(:plan) { create(:plan, organization:, amount_cents: 9_999) }
    let(:tax) { create(:tax, :applied_to_billing_entity, organization:, rate: 19.6) }

    before do
      travel_to(Time.zone.parse("2026-03-01T00:00:00")) do
        applied_coupon
      end
    end

    it "bills the previewed amounts" do
      counts = record_counts
      preview = preview_invoice

      expect(record_counts).to eq(counts)
      expect(applied_coupon.reload).to be_active

      invoice = bill_invoice

      expect(comparable_amounts(preview)).to eq(comparable_amounts(invoice))
      expect(comparable_amounts(invoice)).to eq(
        totals: {
          fees_amount_cents: 12_499, # 9_999 subscription + 25 units * 100
          coupons_amount_cents: 1_000, # fixed coupon
          sub_total_excluding_taxes_amount_cents: 11_499, # 12_499 - 1_000
          taxes_amount_cents: 2_254, # 11_499 * 19.6% = 2_253.804
          sub_total_including_taxes_amount_cents: 13_753, # 11_499 + 2_254
          credit_notes_amount_cents: 0,
          prepaid_credit_amount_cents: 0,
          total_amount_cents: 13_753 # 11_499 after coupon + 2_254 taxes
        },
        fees: [
          # coupon share 1_000 * 2_500 / 12_499 = 200.016, taxes (2_500 - 200.016) * 19.6% = 450.797
          ["charge", 2_500, 451, 25], # 25 units * 100
          # coupon share 1_000 * 9_999 / 12_499 = 799.984, taxes (9_999 - 799.984) * 19.6% = 1_803.007
          ["subscription", 9_999, 1_803, 1] # 31 days of 31
        ]
      )
      expect(invoice).to be_finalized
    end
  end

  context "with a minimum commitment" do
    before { create(:commitment, :minimum_commitment, plan:, amount_cents: 100_000) }

    it "bills the previewed amounts" do
      counts = record_counts
      preview = preview_invoice

      expect(record_counts).to eq(counts)

      invoice = bill_invoice

      expect(comparable_amounts(preview)).to eq(comparable_amounts(invoice))
      expect(comparable_amounts(invoice)[:fees]).to eq(
        [
          ["charge", 2_500, 500, 25], # 25 units * 100, taxed 20%
          ["commitment", 87_500, 17_500, 1], # 100_000 - 10_000 - 2_500, taxed 20%
          ["subscription", 10_000, 2_000, 1] # 31 days of 31, taxed 20%
        ]
      )
      expect(invoice.total_amount_cents).to eq(120_000) # 100_000 fees + 20_000 taxes
    end
  end

  # Current behaviour, not a contract: the preview counts the days up to the end of the termination day, over the
  # days of the next period. A fix makes the preview equal to the invoice.
  context "with a minimum commitment and a pending downgrade" do
    let(:cheaper_plan) { create(:plan, organization:, amount_cents: 1_000) }

    before do
      create(:commitment, :minimum_commitment, plan:, amount_cents: 100_000)

      travel_to(Time.zone.parse("2026-03-15T00:00:00")) do
        create_subscription(
          {external_customer_id: customer.external_id, external_id: subscription.external_id, plan_code: cheaper_plan.code}
        )
      end
    end

    it "previews a larger true-up than the billed one" do
      counts = record_counts
      preview = preview_invoice

      expect(record_counts).to eq(counts)

      invoice = bill_invoice

      expect(subscription.reload).to be_terminated
      expect(comparable_amounts(preview)[:fees]).to eq(
        [
          ["charge", 2_500, 500, 25], # 25 units * 100, taxed 20%
          # 1 March to 1 April is 32 days, over the 30 days of April: 100_000 * 32 / 30 = 106_666.67
          ["commitment", 94_167, 18_833, 1], # 106_667 - 10_000 - 2_500, taxes 18_833.4
          ["subscription", 10_000, 2_000, 1] # 31 days of 31, taxed 20%
        ]
      )
      expect(comparable_amounts(invoice)[:fees]).to eq(
        [
          ["charge", 2_500, 500, 25],
          ["commitment", 87_500, 17_500, 1], # 31 days of 31: 100_000 - 10_000 - 2_500
          ["subscription", 10_000, 2_000, 1]
        ]
      )
    end
  end

  # Current behaviour, not a contract: the preview deducts the subscription fee of April, the invoice deducts the
  # prorated subscription fee of March. A fix makes the preview equal to the invoice.
  context "with a minimum commitment, a plan paid in advance and a prorated first period" do
    let(:plan) { create(:plan, :pay_in_advance, organization:, amount_cents: 10_000) }
    let(:subscription) do
      create(
        :subscription,
        :pending,
        customer:,
        plan:,
        billing_time: :calendar,
        subscription_at: Time.zone.parse("2026-03-15T00:00:00")
      )
    end
    let(:event) do
      create(
        :event,
        organization:,
        customer:,
        subscription:,
        code: billable_metric.code,
        timestamp: Time.zone.parse("2026-03-16T10:00:00"),
        properties: {billable_metric.field_name => 25}
      )
    end

    before do
      create(:commitment, :minimum_commitment, plan:, amount_cents: 100_000)

      travel_to(Time.zone.parse("2026-03-15T01:00:00")) do
        clock_job { Clock::ActivateSubscriptionsJob.perform_later }
      end
    end

    # The first invoice is the one of 15 March.
    def bill_invoice
      travel_to(Time.zone.parse("2026-04-01T01:00:00")) { perform_billing }

      customer.invoices.subscription.order(:created_at).last
    end

    it "previews a smaller true-up than the billed one" do
      first_invoice = customer.invoices.subscription.sole
      # 15 to 31 March: 10_000 * 17 / 31 = 5_483.87, taxes 1_096.8. No true-up on the first invoice.
      expect(comparable_amounts(first_invoice)[:fees]).to eq([["subscription", 5_484, 1_097, 1]])

      counts = record_counts
      preview = preview_invoice

      expect(record_counts).to eq(counts)

      invoice = bill_invoice

      expect(invoice).not_to eq(first_invoice)
      # The commitment of March is 100_000 * 17 / 31 = 54_838.71, rounded to 54_839, on both sides.
      expect(comparable_amounts(preview)[:fees]).to eq(
        [
          ["charge", 2_500, 500, 25], # 25 units * 100, taxed 20%
          ["commitment", 42_339, 8_468, 1], # 54_839 - 10_000 (April) - 2_500, taxes 8_467.8
          ["subscription", 10_000, 2_000, 1] # April, taxed 20%
        ]
      )
      expect(comparable_amounts(invoice)[:fees]).to eq(
        [
          ["charge", 2_500, 500, 25],
          ["commitment", 46_855, 9_371, 1], # 54_839 - 5_484 (March) - 2_500, taxed 20%
          ["subscription", 10_000, 2_000, 1]
        ]
      )
    end
  end

  # Current behaviour, not a contract: both true-ups deduct the fee created when the event was received. They differ by
  # the fee of the units carried into April. The preview deducts every fee of the previewed invoice. The invoice deducts
  # this fee from the previous period only, and there is none.
  context "with a minimum commitment and a recurring charge paid in advance" do
    let(:billable_metric) { create(:sum_billable_metric, :recurring, organization:) }
    let(:charge) { create(:standard_charge, :pay_in_advance, plan:, billable_metric:, properties: {amount: "1"}) }
    let(:event) { nil } # sent to the API below, so that the fee paid in advance is created
    let(:advance_invoice) { customer.invoices.subscription.order(:created_at).first }

    before do
      create(:commitment, :minimum_commitment, plan:, amount_cents: 100_000)

      travel_to(Time.zone.parse("2026-03-02T10:00:00")) do
        create_event(
          {
            code: billable_metric.code,
            external_subscription_id: subscription.external_id,
            properties: {billable_metric.field_name => 25}
          }
        )
      end
    end

    # The first invoice is the one of the event of 2 March.
    def bill_invoice
      travel_to(Time.zone.parse("2026-04-01T01:00:00")) { perform_billing }

      customer.invoices.subscription.order(:created_at).last
    end

    it "previews a smaller true-up than the billed one" do
      expect(customer.invoices.sole).to eq(advance_invoice)
      expect(advance_invoice.fees.sole).to be_pay_in_advance
      expect(comparable_amounts(advance_invoice)).to eq(
        totals: {
          fees_amount_cents: 2_500, # 25 units * 100
          coupons_amount_cents: 0,
          sub_total_excluding_taxes_amount_cents: 2_500, # 2_500 - 0
          taxes_amount_cents: 500, # 2_500 * 20%
          sub_total_including_taxes_amount_cents: 3_000, # 2_500 + 500
          credit_notes_amount_cents: 0,
          prepaid_credit_amount_cents: 0,
          total_amount_cents: 3_000 # 2_500 fees + 500 taxes
        },
        fees: [["charge", 2_500, 500, 25]] # 25 units * 100, taxed 20%
      )

      counts = record_counts
      preview = preview_invoice

      expect(record_counts).to eq(counts)

      invoice = bill_invoice

      expect(customer.invoices.count).to eq(2)
      expect(invoice).not_to eq(advance_invoice)
      expect(comparable_amounts(preview)).to eq(
        totals: {
          fees_amount_cents: 97_500, # 10_000 subscription + 2_500 charge + 85_000 true-up
          coupons_amount_cents: 0,
          sub_total_excluding_taxes_amount_cents: 97_500, # 97_500 - 0
          taxes_amount_cents: 19_500, # 97_500 * 20%
          sub_total_including_taxes_amount_cents: 117_000, # 97_500 + 19_500
          credit_notes_amount_cents: 0,
          prepaid_credit_amount_cents: 0,
          total_amount_cents: 117_000 # 97_500 fees + 19_500 taxes
        },
        fees: [
          ["charge", 2_500, 500, 25], # 25 units carried into April * 100, taxed 20%
          ["commitment", 85_000, 17_000, 1], # 100_000 - 10_000 - 2_500 (2 March) - 2_500 (April), taxed 20%
          ["subscription", 10_000, 2_000, 1] # 31 days of 31, taxed 20%
        ]
      )
      expect(comparable_amounts(invoice)).to eq(
        totals: {
          fees_amount_cents: 100_000, # 10_000 subscription + 2_500 charge + 87_500 true-up
          coupons_amount_cents: 0,
          sub_total_excluding_taxes_amount_cents: 100_000, # 100_000 - 0
          taxes_amount_cents: 20_000, # 100_000 * 20%
          sub_total_including_taxes_amount_cents: 120_000, # 100_000 + 20_000
          credit_notes_amount_cents: 0,
          prepaid_credit_amount_cents: 0,
          total_amount_cents: 120_000 # 100_000 fees + 20_000 taxes
        },
        fees: [
          ["charge", 2_500, 500, 25], # 25 units carried into April * 100, taxed 20%
          ["commitment", 87_500, 17_500, 1], # 100_000 - 10_000 - 2_500 (2 March), taxed 20%
          ["subscription", 10_000, 2_000, 1] # 31 days of 31, taxed 20%
        ]
      )
    end
  end
end
