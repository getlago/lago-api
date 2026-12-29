# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::FinalizeOpenCreditService do
  let(:service) { described_class.new(invoice:) }

  let(:organization) { create(:organization, email_settings: Organization::EMAIL_SETTINGS) }
  let(:invoice) { create(:invoice, organization:, invoice_type: "credit", status: :open, payment_due_date: 1.week.ago.to_date) }

  before do
    if invoice
      allow(invoice).to receive(:should_sync_invoice?).and_return(true)
    end
  end

  describe ".call" do
    it "updates invoice status and enqueues necessary jobs" do
      result = described_class.call(invoice:)

      expect(result.invoice.status).to eq("finalized")
      expect(result.invoice.issuing_date).to be_today
      expect(result.invoice.payment_due_date).to be_today

      expect(SendWebhookJob).to have_been_enqueued.with("invoice.paid_credit_added", result.invoice)
      expect(Invoices::GenerateDocumentsJob).to have_been_enqueued.with(invoice: result.invoice, notify: false)
      expect(Integrations::Aggregator::Invoices::CreateJob).to have_been_enqueued.with(invoice: result.invoice)
      expect(Utils::ActivityLog).to have_produced("invoice.paid_credit_added").with(invoice)
    end

    context "when the invoice carries a wallet payment term" do
      let(:invoice) do
        create(
          :invoice,
          organization:,
          invoice_type: "credit",
          status: :open,
          issuing_date: 3.days.ago.to_date,
          payment_due_date: 7.days.from_now.to_date,
          payment_term: {"term_type" => "net", "days" => 10},
          payment_term_source: "wallet",
          net_payment_term: 10
        )
      end

      it "moves both dates to the payment day and keeps the term snapshot" do
        result = described_class.call(invoice:)

        expect(result.invoice.issuing_date).to be_today
        expect(result.invoice.payment_due_date).to be_today
        expect(result.invoice.payment_term).to eq("term_type" => "net", "days" => 10)
        expect(result.invoice.payment_term_source).to eq("wallet")
      end
    end

    context "when invoice is already finalized" do
      let(:invoice) { create(:invoice, organization:, invoice_type: "credit", status: :finalized) }

      it "does not update invoice status" do
        result = service.call

        expect(result.invoice.status).to eq("finalized")

        expect(SendWebhookJob).not_to have_been_enqueued
        expect(Invoices::GenerateDocumentsJob).not_to have_been_enqueued
        expect(Integrations::Aggregator::Invoices::CreateJob).not_to have_been_enqueued
        expect(SegmentTrackJob).not_to have_been_enqueued
      end
    end

    context "when invoice is not found" do
      let(:invoice) { nil }

      it "returns not found failure" do
        result = service.call

        expect(result).not_to be_success
        expect(result.error.error_code).to eq("invoice_not_found")
      end
    end

    context "with the integrations of the customer" do
      let(:customer) { create(:customer, organization:) }
      let(:invoice) { create(:invoice, organization:, customer:, invoice_type: "credit", status: :open, payment_status: :succeeded) }

      before do
        allow(invoice).to receive(:should_sync_invoice?).and_call_original
        allow(Invoices::Payments::CreateService).to receive(:call_async)
      end

      it_behaves_like "publishes a finalized invoice", webhook: "invoice.paid_credit_added", payment: false, order: :no_payment,
        before_commit: [
          SendWebhookJob,
          Utils::ActivityLog,
          Invoices::GenerateDocumentsJob,
          Integrations::Aggregator::Invoices::CreateJob,
          Integrations::Aggregator::Invoices::Hubspot::CreateJob
        ] do
        let(:publish_call) { described_class.call(invoice:) }
      end

      it "requests no payment, as the invoice is already paid" do
        result = described_class.call(invoice:)

        expect(result.invoice).to be_finalized
        expect(Invoices::Payments::CreateService).not_to have_received(:call_async)
      end
    end

    context "with lago_premium", :premium do
      it "enqueues GenerateDocumentsJob with email true" do
        result = described_class.call(invoice:)

        expect(Invoices::GenerateDocumentsJob).to have_been_enqueued.with(invoice: result.invoice, notify: true)
      end

      context "when the billing entity does not send finalized invoices by email" do
        before { invoice.billing_entity.update!(email_settings: ["credit_note.created"]) }

        it "enqueues GenerateDocumentsJob with email false" do
          result = described_class.call(invoice:)

          expect(Invoices::GenerateDocumentsJob).to have_been_enqueued.with(invoice: result.invoice, notify: false)
        end
      end
    end
  end
end
