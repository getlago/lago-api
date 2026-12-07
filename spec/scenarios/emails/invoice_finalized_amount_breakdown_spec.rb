# frozen_string_literal: true

require "rails_helper"

describe "Invoice finalized email amount breakdown", :premium do
  let(:organization) { create(:organization, webhook_url: nil) }
  let(:customer) { organization.customers.find_by(external_id: "customer-breakdown") }

  before do
    stub_pdf_generation
    organization.default_billing_entity.update!(email: "billing@example.com", email_settings: ["invoice.finalized"])
  end

  it "shows the invoice total, each deduction and the amount due of the billed invoice" do
    travel_to(DateTime.new(2024, 3, 1)) do
      create_tax({name: "VAT", code: "vat_20", rate: 20.0, applied_to_organization: true})
      create_or_update_customer({external_id: "customer-breakdown", email: "customer@example.com", currency: "USD"})
      create_plan(
        {
          name: "Monthly",
          code: "monthly",
          interval: "monthly",
          amount_cents: 5_000,
          amount_currency: "USD",
          pay_in_advance: false
        }
      )
      create_coupon(
        {
          name: "Ten off",
          code: "ten_off",
          coupon_type: "fixed_amount",
          frequency: "once",
          amount_cents: 1_000,
          amount_currency: "USD",
          expiration: "no_expiration",
          reusable: false
        }
      )
      apply_coupon({external_customer_id: customer.external_id, coupon_code: "ten_off"})

      create_subscription(
        {
          external_customer_id: customer.external_id,
          external_id: "sub-breakdown",
          plan_code: "monthly",
          billing_time: "calendar"
        }
      )

      create_wallet(
        {
          external_customer_id: customer.external_id,
          name: "Credits",
          rate_amount: "1",
          currency: "USD",
          granted_credits: "10",
          paid_credits: "30",
          invoice_requires_successful_payment: false
        }
      )

      # Settle the purchased credits so the wallet can spend them on the subscription invoice.
      credit_invoice = customer.invoices.credit.sole
      update_invoice(credit_invoice, {payment_status: "succeeded"})
      perform_all_enqueued_jobs
    end

    ActionMailer::Base.deliveries.clear

    travel_to(DateTime.new(2024, 4, 1, 1)) do
      perform_billing
      perform_all_enqueued_jobs
    end

    invoice = customer.subscriptions.sole.invoices.subscription.sole
    expect(invoice).to be_finalized
    expect(invoice).to have_attributes(
      currency: "USD",
      fees_amount_cents: 5_000, # full March: the subscription starts on 1 March
      coupons_amount_cents: 1_000,
      sub_total_excluding_taxes_amount_cents: 4_000, # 5000 fees - 1000 coupon
      taxes_amount_cents: 800, # 20% of 4000
      sub_total_including_taxes_amount_cents: 4_800, # 4000 + 800 taxes
      credit_notes_amount_cents: 0,
      progressive_billing_credit_amount_cents: 0,
      prepaid_granted_credit_amount_cents: 1_000, # all 10 granted credits
      prepaid_purchased_credit_amount_cents: 3_000, # all 30 purchased credits
      total_amount_cents: 800 # 4800 - 1000 granted - 3000 purchased
    )

    mails = ActionMailer::Base.deliveries.select { |m| m.subject.include?(invoice.number) }
    expect(mails.size).to eq(1)

    rows = breakdown_rows(mails.first.html_part.body.decoded)
    expect(rows).to eq(
      [
        "Invoice total (incl. tax) $48.00",
        "Amount due $8.00",
        "Amount (excl. tax) $50.00",
        "Coupons -$10.00",
        "Subtotal (excl. tax) $40.00",
        "Taxes $8.00",
        "Subtotal (incl. tax) $48.00",
        "Free credits -$10.00",
        "Prepaid credits -$30.00",
        "Total due $8.00"
      ]
    )
    expect(rows).not_to include(a_string_starting_with("Credit notes"))
  end
end
