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
end
