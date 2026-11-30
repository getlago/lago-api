# frozen_string_literal: true

require "rails_helper"

describe "Large invoice webhook fees", :premium do
  let(:organization) { create(:organization, webhook_url:, email_settings: []) }
  let(:webhook_url) { "http://lago.test/wh" }
  let(:external_customer_id) { "large-invoice-customer" }
  let(:customer) { organization.customers.find_by(external_id: external_customer_id) }
  let(:invoice) { customer.invoices.sole }

  # A subscription fee + one fee per charge with usage (2 charges) = 3 kept fees on the invoice.
  let(:invoice_fees_count) { 3 }
  let(:threshold) { invoice_fees_count }

  # Keys of the v1 invoice.created body built with the flag off.
  let(:created_invoice_keys) do
    %w[
      lago_id billing_entity_code sequential_id number purchase_order_number issuing_date payment_due_date
      net_payment_term payment_term invoice_type status payment_status payment_dispute_lost_at payment_overdue
      currency fees_amount_cents taxes_amount_cents progressive_billing_credit_amount_cents
      progressive_billing_trigger coupons_amount_cents credit_notes_amount_cents
      sub_total_excluding_taxes_amount_cents sub_total_including_taxes_amount_cents total_amount_cents
      total_due_amount_cents total_paid_amount_cents total_offsetted_credit_note_amount_cents
      prepaid_credit_amount_cents prepaid_granted_credit_amount_cents prepaid_purchased_credit_amount_cents
      file_url file_url_expires_at xml_url xml_url_expires_at web_url version_number self_billed created_at
      updated_at voided_at customer subscriptions billing_periods fees credits applied_taxes
      applied_invoice_custom_sections
    ]
  end

  # Same base keys, with error_details in place of applied_invoice_custom_sections.
  let(:drafted_invoice_keys) { created_invoice_keys - ["applied_invoice_custom_sections"] + ["error_details"] }

  before do
    stub_request(:post, webhook_url).to_return(status: 200, body: "", headers: {})
    stub_const("Webhooks::Invoices::ProductCatalogPayload::LARGE_INVOICE_FEES_THRESHOLD", threshold)
  end

  def stored_payload(webhook_type)
    organization.webhooks.where(webhook_type:, object: invoice).sole.payload["invoice"]
  end

  def bill_the_subscription
    travel_to(Time.zone.parse("2024-03-05T10:00:00")) do
      create_metric({name: "Calls", code: "calls", aggregation_type: "count_agg"})
      create_metric({name: "Storage", code: "storage", aggregation_type: "sum_agg", field_name: "gb"})
      create_plan({
        name: "Monthly",
        code: "monthly",
        interval: "monthly",
        amount_cents: 10_000,
        amount_currency: "EUR",
        pay_in_advance: false,
        charges: [
          {billable_metric_id: organization.billable_metrics.find_by(code: "calls").id, charge_model: "standard", properties: {amount: "1"}},
          {billable_metric_id: organization.billable_metrics.find_by(code: "storage").id, charge_model: "standard", properties: {amount: "2"}}
        ]
      })
      create_or_update_customer({
        external_id: external_customer_id,
        currency: "EUR",
        billing_configuration: {invoice_grace_period: 2}
      })
      create_subscription({
        external_customer_id:,
        external_id: "large-invoice-subscription",
        plan_code: "monthly",
        billing_time: "calendar"
      })
    end

    # One event per metric, so each charge bills a non-zero fee.
    travel_to(Time.zone.parse("2024-03-10T10:00:00")) do
      create_event({code: "calls", transaction_id: SecureRandom.uuid, external_subscription_id: "large-invoice-subscription"})
      create_event({
        code: "storage",
        transaction_id: SecureRandom.uuid,
        external_subscription_id: "large-invoice-subscription",
        properties: {gb: 5}
      })
    end

    # The grace period keeps the invoice as a draft: invoice.drafted is sent at billing.
    travel_to(Time.zone.parse("2024-04-01T01:00:00")) { perform_billing }

    # The grace period is over: the invoice is finalized and invoice.created is sent.
    travel_to(Time.zone.parse("2024-04-03T02:00:00")) { perform_finalize_refresh }
  end

  context "with the flag on and the invoice at the threshold" do
    before { organization.enable_feature_flag!(:omit_large_invoice_webhook_fees) }

    it "stores the invoice.drafted and invoice.created webhooks without fees" do
      bill_the_subscription

      expect(invoice).to be_finalized
      expect(invoice.fees.count).to eq(invoice_fees_count)

      drafted = stored_payload("invoice.drafted")
      expect(drafted).not_to have_key("fees")
      expect(drafted.keys).to match_array(drafted_invoice_keys - ["fees"])

      created = stored_payload("invoice.created")
      expect(created).not_to have_key("fees")
      expect(created.keys).to match_array(created_invoice_keys - ["fees"])
    end

    it "resends the stored payload on retry once the flag is off" do
      bill_the_subscription

      webhook = organization.webhooks.where(webhook_type: "invoice.created", object: invoice).sole
      webhook.update!(status: :failed)
      organization.disable_feature_flag!(:omit_large_invoice_webhook_fees)
      WebMock.reset_executed_requests!

      result = Webhooks::RetryService.call(webhook:)
      perform_all_enqueued_jobs

      expect(result).to be_success
      expect(webhook.payload["invoice"]).not_to have_key("fees")
      expect(
        a_request(:post, webhook_url).with { |req| JSON.parse(req.body) == webhook.payload }
      ).to have_been_made.once
      expect(webhook.reload).to be_succeeded
    end
  end

  context "with the flag on and the invoice one fee below the threshold" do
    let(:threshold) { invoice_fees_count + 1 }

    before { organization.enable_feature_flag!(:omit_large_invoice_webhook_fees) }

    it "stores the invoice.drafted and invoice.created webhooks with fees" do
      bill_the_subscription

      drafted = stored_payload("invoice.drafted")
      expect(drafted.keys).to match_array(drafted_invoice_keys)
      expect(drafted["fees"].size).to eq(invoice_fees_count)

      created = stored_payload("invoice.created")
      expect(created.keys).to match_array(created_invoice_keys)
      expect(created["fees"].size).to eq(invoice_fees_count)
    end
  end

  context "with the flag off and the invoice at the threshold" do
    it "stores the invoice.drafted and invoice.created webhooks with fees" do
      bill_the_subscription

      expect(invoice.fees.count).to eq(invoice_fees_count)

      drafted = stored_payload("invoice.drafted")
      expect(drafted.keys).to match_array(drafted_invoice_keys)
      expect(drafted["fees"].size).to eq(invoice_fees_count)

      created = stored_payload("invoice.created")
      expect(created.keys).to match_array(created_invoice_keys)
      expect(created["fees"].size).to eq(invoice_fees_count)
    end
  end
end
