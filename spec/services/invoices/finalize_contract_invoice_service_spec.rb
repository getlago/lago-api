# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::FinalizeContractInvoiceService do
  subject(:result) { described_class.call(invoice:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:invoice_type) { :contract }
  let(:invoice_status) { :generating }
  let(:total_amount_cents) { 600 }
  let(:issuing_date) { Date.new(2026, 12, 7) }
  let(:expected_finalization_date) { Date.new(2026, 12, 7) }
  let(:payment_due_date) { Date.new(2027, 1, 6) } # 2026-12-07 + 30 days
  let(:invoice) do
    create(
      :invoice,
      organization:,
      customer:,
      invoice_type:,
      status: invoice_status,
      payment_status: :pending,
      total_amount_cents:,
      fees_amount_cents: total_amount_cents,
      issuing_date:,
      expected_finalization_date:,
      payment_due_date:,
      payment_term: {term_type: "net", days: 30},
      net_payment_term: 30
    )
  end

  before do
    allow(Invoices::Payments::CreateService).to receive(:call_async)
  end

  it "finalizes the invoice and publishes it once" do
    expect(result).to be_success
    expect(result.invoice).to be_finalized
    expect(invoice.reload).to be_finalized
    expect(invoice.payment_status).to eq("pending")
    expect(SendWebhookJob).to have_been_enqueued.once.with("invoice.created", invoice)
    expect(Invoices::GenerateDocumentsJob).to have_been_enqueued.once.with(invoice:, notify: false)
    expect(Utils::ActivityLog).to have_produced("invoice.created").with(invoice).after_commit.once
    expect(Invoices::Payments::CreateService).to have_received(:call_async).once.with(invoice:)
  end

  it "does not sync the invoice with integrations the customer does not use" do
    result

    expect(Integrations::Aggregator::Invoices::CreateJob).not_to have_been_enqueued
    expect(Integrations::Aggregator::Invoices::Hubspot::CreateJob).not_to have_been_enqueued
  end

  context "when the customer syncs invoices to Hubspot" do
    before do
      integration = create(:hubspot_integration, organization:, sync_invoices: true)
      create(:hubspot_customer, integration:, customer:)
    end

    it "enqueues the Hubspot sync" do
      result

      expect(Integrations::Aggregator::Invoices::Hubspot::CreateJob).to have_been_enqueued.once.with(invoice:)
    end
  end

  context "when the invoice syncs to an accounting integration" do
    before { allow(invoice).to receive(:should_sync_invoice?).and_return(true) }

    it "enqueues the accounting sync" do
      result

      expect(Integrations::Aggregator::Invoices::CreateJob).to have_been_enqueued.once.with(invoice:)
    end
  end

  # Current behaviour: the payment is requested before the HubSpot job, and not last as in most other services.
  # A contract invoice is not synced to accounting, even when the customer has an accounting integration.
  it_behaves_like "publishes an invoice in order", webhook: "invoice.created", steps: [
    SendWebhookJob,
    Utils::ActivityLog,
    Invoices::GenerateDocumentsJob,
    Invoices::Payments::CreateService,
    Integrations::Aggregator::Invoices::Hubspot::CreateJob
  ] do
    let(:publish_call) { described_class.call(invoice:) }
  end

  context "when the caller holds a transaction" do
    before do
      integration = create(:hubspot_integration, organization:, sync_invoices: true)
      create(:hubspot_customer, integration:, customer:)
    end

    it "enqueues the publish jobs only after the commit of the caller" do
      ApplicationRecord.transaction do
        result

        expect(SendWebhookJob).not_to have_been_enqueued
        expect(Invoices::GenerateDocumentsJob).not_to have_been_enqueued
        expect(Integrations::Aggregator::Invoices::Hubspot::CreateJob).not_to have_been_enqueued
      end

      expect(SendWebhookJob).to have_been_enqueued.once.with("invoice.created", invoice)
      expect(Invoices::GenerateDocumentsJob).to have_been_enqueued.once.with(invoice:, notify: false)
      expect(Integrations::Aggregator::Invoices::Hubspot::CreateJob).to have_been_enqueued.once.with(invoice:)
    end
  end

  context "with a premium license", :premium do
    it "notifies the customer" do
      result

      expect(Invoices::GenerateDocumentsJob).to have_been_enqueued.once.with(invoice:, notify: true)
    end

    context "when the billing entity does not send the finalized email" do
      before { invoice.billing_entity.update!(email_settings: []) }

      it "does not notify the customer" do
        result

        expect(Invoices::GenerateDocumentsJob).to have_been_enqueued.once.with(invoice:, notify: false)
      end
    end
  end

  context "when the invoice is a draft" do
    let(:invoice_status) { :draft }

    it "leaves it to the draft finalization flow" do
      travel_to(Time.zone.parse("2026-12-08T10:00:00Z")) { result }

      expect(result).to be_success
      expect(invoice.reload).to be_draft
      expect(invoice.issuing_date).to eq(Date.new(2026, 12, 7))
      expect(invoice.payment_due_date).to eq(Date.new(2027, 1, 6))
      expect(SendWebhookJob).not_to have_been_enqueued
    end
  end

  context "when the total amount is zero" do
    let(:total_amount_cents) { 0 }
    let(:customer) { create(:customer, organization:, finalize_zero_amount_invoice: "finalize") }

    it "finalizes the invoice as paid" do
      expect(result).to be_success
      expect(invoice.reload).to be_finalized
      expect(invoice.payment_status).to eq("succeeded")
      expect(SendWebhookJob).to have_been_enqueued.once.with("invoice.created", invoice)
    end
  end

  context "when the invoice closes during finalization" do
    let(:total_amount_cents) { 0 }
    let(:customer) { create(:customer, organization:, finalize_zero_amount_invoice: "skip") }

    it "publishes nothing" do
      expect(result).to be_success
      expect(invoice.reload).to be_closed
      expect(invoice.payment_status).to eq("succeeded")
      expect(SendWebhookJob).not_to have_been_enqueued
      expect(Invoices::GenerateDocumentsJob).not_to have_been_enqueued
      expect(Utils::ActivityLog).not_to have_produced.after_commit
      expect(Invoices::Payments::CreateService).not_to have_received(:call_async)
    end
  end

  context "when the invoice is already finalized" do
    let(:invoice_status) { :finalized }

    it "does not publish it again" do
      expect(result).to be_success
      expect(SendWebhookJob).not_to have_been_enqueued
      expect(Invoices::GenerateDocumentsJob).not_to have_been_enqueued
      expect(Utils::ActivityLog).not_to have_produced.after_commit
      expect(Invoices::Payments::CreateService).not_to have_received(:call_async)
    end
  end

  context "when the invoice is not a contract invoice" do
    let(:invoice_type) { :subscription }

    it "does not finalize or publish it" do
      travel_to(Time.zone.parse("2026-12-08T10:00:00Z")) { result }

      expect(result).to be_success
      expect(invoice.reload).to be_generating
      expect(invoice.issuing_date).to eq(Date.new(2026, 12, 7))
      expect(invoice.payment_due_date).to eq(Date.new(2027, 1, 6))
      expect(SendWebhookJob).not_to have_been_enqueued
      expect(Invoices::GenerateDocumentsJob).not_to have_been_enqueued
      expect(Utils::ActivityLog).not_to have_produced.after_commit
    end
  end

  describe "issuing date" do
    context "when the invoice is finalized on its billing day" do
      it "keeps its issuing and payment due dates" do
        travel_to(Time.zone.parse("2026-12-07T10:00:00Z")) { result }

        expect(invoice.reload).to be_finalized
        expect(invoice.issuing_date).to eq(Date.new(2026, 12, 7))
        expect(invoice.payment_due_date).to eq(Date.new(2027, 1, 6))
      end
    end

    context "when the invoice is finalized after its billing day" do
      it "issues it on the finalization day and recomputes the payment due date" do
        travel_to(Time.zone.parse("2026-12-08T10:00:00Z")) { result }

        expect(invoice.reload).to be_finalized
        expect(invoice.issuing_date).to eq(Date.new(2026, 12, 8))
        expect(invoice.payment_due_date).to eq(Date.new(2027, 1, 7)) # 2026-12-08 + net 30 days
      end
    end

    context "when the customer is in a timezone behind UTC" do
      let(:customer) { create(:customer, organization:, timezone: "America/Los_Angeles") }

      it "keeps the dates while the customer's day is still the billing day" do
        # 2026-12-08T05:00Z is 2026-12-07T21:00 in Los Angeles (UTC-8)
        travel_to(Time.zone.parse("2026-12-08T05:00:00Z")) { result }

        expect(invoice.reload).to be_finalized
        expect(invoice.issuing_date).to eq(Date.new(2026, 12, 7))
        expect(invoice.payment_due_date).to eq(Date.new(2027, 1, 6))
      end

      it "uses the customer's day once it is after the billing day" do
        # 2026-12-08T09:00Z is 2026-12-08T01:00 in Los Angeles (UTC-8)
        travel_to(Time.zone.parse("2026-12-08T09:00:00Z")) { result }

        expect(invoice.reload).to be_finalized
        expect(invoice.issuing_date).to eq(Date.new(2026, 12, 8))
        expect(invoice.payment_due_date).to eq(Date.new(2027, 1, 7)) # 2026-12-08 + net 30 days
      end
    end

    context "when the customer keeps the anchor date" do
      let(:customer) do
        create(:customer, organization:, subscription_invoice_issuing_date_adjustment: "keep_anchor")
      end

      it "issues a backdated invoice on the finalization day" do
        travel_to(Time.zone.parse("2026-12-08T10:00:00Z")) { result }

        expect(invoice.reload).to be_finalized
        expect(invoice.issuing_date).to eq(Date.new(2026, 12, 8))
        expect(invoice.payment_due_date).to eq(Date.new(2027, 1, 7)) # 2026-12-08 + net 30 days
      end

      context "when an on-time renewal is retried the next day" do
        let(:contract) { create(:contract, customer:, organization:) }

        before do
          create(:billing_operation, organization:, invoice:, customer:, reason: :periodic_continuation,
            billing_at: Time.utc(2026, 12, 7), processed_at: Time.utc(2026, 12, 7, 12),
            contract_rate_card: create(:contract_rate_card, organization:, contract:))
        end

        it "preserves the original issue and due dates" do
          travel_to(Time.utc(2026, 12, 8, 10)) { result }

          expect(invoice.reload.status).to eq("finalized")
          expect(invoice.issuing_date).to eq(issuing_date)
          expect(invoice.payment_due_date).to eq(payment_due_date)
        end
      end

      context "when the invoice is finalized on time" do
        let(:issuing_date) { Date.new(2026, 12, 1) }
        let(:expected_finalization_date) { Date.new(2026, 12, 1) }
        let(:payment_due_date) { Date.new(2026, 12, 31) } # 2026-12-01 + 30 days

        it "keeps the created issuing date" do
          travel_to(Time.zone.parse("2026-12-01T10:00:00Z")) { result }

          expect(invoice.reload).to be_finalized
          expect(invoice.issuing_date).to eq(Date.new(2026, 12, 1))
          expect(invoice.payment_due_date).to eq(Date.new(2026, 12, 31))
        end
      end
    end

    context "when the customer anchors the issuing date on the period end" do
      let(:customer) do
        create(
          :customer,
          organization:,
          subscription_invoice_issuing_date_anchor: "current_period_end",
          subscription_invoice_issuing_date_adjustment: "align_with_finalization_date"
        )
      end
      let(:issuing_date) { Date.new(2026, 11, 30) } # billing day 2026-12-01 - 1 day
      let(:expected_finalization_date) { Date.new(2026, 12, 1) }
      let(:payment_due_date) { Date.new(2026, 12, 30) } # 2026-11-30 + 30 days

      it "keeps the day before the billing day when finalized on time" do
        travel_to(Time.zone.parse("2026-12-01T10:00:00Z")) { result }

        expect(invoice.reload).to be_finalized
        expect(invoice.issuing_date).to eq(Date.new(2026, 11, 30))
        expect(invoice.payment_due_date).to eq(Date.new(2026, 12, 30))
      end

      it "issues a backdated invoice on the finalization day" do
        travel_to(Time.zone.parse("2026-12-07T10:00:00Z")) { result }

        expect(invoice.reload).to be_finalized
        expect(invoice.issuing_date).to eq(Date.new(2026, 12, 7))
        expect(invoice.payment_due_date).to eq(Date.new(2027, 1, 6)) # 2026-12-07 + net 30 days
      end
    end
  end
end
