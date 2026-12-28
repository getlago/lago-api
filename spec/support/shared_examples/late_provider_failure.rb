# frozen_string_literal: true

# The including group defines `provider` and `report`, the provider's arguments of `update_payment_status`.
RSpec.shared_examples "a failure reported after a manual payment" do |payable_type|
  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:invoice) { create(:invoice, organization:, customer:, invoice_type:, total_amount_cents: 200, ready_for_payment_processing: true) }
  let(:payable) do
    next invoice if payable_type == :invoice

    create(:payment_request, organization:, customer:, amount_cents: 200, amount_currency: "EUR", invoices: [invoice])
  end
  let(:payment) { create(:payment, payable:, payment_provider: provider, status: "processing", payable_payment_status: "processing") }
  let(:manual_amount_cents) { 200 }

  before do
    paid = false

    allow(Invoices::UpdateService).to receive(:call).and_wrap_original do |update, **args|
      unless paid
        paid = true
        Payments::ManualCreateService.call!(
          organization:, params: {invoice_id: invoice.id, amount_cents: manual_amount_cents, reference: "wire-1"}
        )
      end

      update.call(**args)
    end
  end

  [
    ["v1 subscription", :subscription, nil],
    ["v1 credit", :credit, Invoices::PrepaidCreditJob],
    ["v2 contract", :contract, nil],
    ["v2 credit purchase", :credit_purchase, Invoices::ResolveCreditPurchasePaymentJob]
  ].each do |name, type, credits_job|
    context "with a #{name} invoice", :premium do
      let(:invoice_type) { type }

      it "keeps the invoice paid" do
        expect(described_class.call(:update_payment_status, **report)).to be_success

        expect(payment.reload).to be_failed
        expect(invoice.reload).to have_attributes(payment_status: "succeeded", total_paid_amount_cents: 200)
        expect(Invoices::PrepaidCreditJob).not_to have_been_enqueued.with(invoice, :failed)
        expect(Invoices::ResolveCreditPurchasePaymentJob).not_to have_been_enqueued.with(invoice, :failed)
        expect(SendWebhookJob).to have_been_enqueued.with("invoice.payment_status_updated", invoice).once
        expect(credits_job).to have_been_enqueued.with(invoice, :succeeded) if credits_job
      end
    end
  end

  context "when the manual payment covers part of the invoice", :premium do
    let(:invoice_type) { :subscription }
    let(:manual_amount_cents) { 50 }

    it "marks the invoice payment as failed" do
      expect(described_class.call(:update_payment_status, **report)).to be_success

      expect(invoice.reload).to have_attributes(payment_status: "failed", total_paid_amount_cents: 50)
    end
  end
end
