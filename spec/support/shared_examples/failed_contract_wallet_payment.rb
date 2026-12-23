# frozen_string_literal: true

RSpec.shared_examples "a failed contract wallet payment" do |refused:|
  let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let(:customer) { create(:customer, organization:, currency: "USD", payment_provider: provider.payment_type, payment_provider_code: provider.code) }
  let(:wallet) { create(:catalog_wallet, organization:, customer:, currency: "USD") }
  let(:invoice) do
    create(:invoice, :credit_purchase, organization:, customer:, currency: "USD", total_amount_cents: 5000,
      status: :finalized, payment_status: :pending)
  end
  let(:entry) do
    create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, invoice:,
      invoice_requires_successful_payment: false, purchase_amount_cents: 5000)
  end
  let(:payment) { create(:payment, payable:, payment_provider: provider, status: "processing", payable_payment_status: "processing") }
  let(:metadata) { {"lago_payable_type" => payable.class.name, "lago_payable_id" => payable.id, "lago_customer_id" => customer.id} }

  before do
    entry
    payment
  end

  shared_examples "a failed top-up" do
    it "reports a failed transaction and sends payment_failure only for a refusal" do
      expect(event_service.call).to be_success
      perform_enqueued_jobs(only: Invoices::ResolveCreditPurchasePaymentJob)
      perform_enqueued_jobs(only: SendWebhookJob)

      expect(invoice.reload).to be_payment_failed
      expect(invoice.credit_purchase_payment_refused?).to eq(refused)
      expect(entry.reload).to be_failed
      expected = ["contract_wallet_transaction.updated"]
      expected << "contract_wallet_transaction.payment_failure" if refused
      expect(organization.webhooks.where(object_id: entry.id).pluck(:webhook_type)).to match_array(expected)
    end

    context "when another payment succeeds before the callback locks the invoice" do
      before do
        allow(Invoices::UpdateService).to receive(:call).and_wrap_original do |update, **args|
          update.call(invoice: Invoice.find(invoice.id), params: {payment_status: :succeeded}).raise_if_error!
          update.call(**args)
        end
      end

      it "keeps the successful payment and settles the top-up once" do
        expect { event_service.call }.not_to have_enqueued_job(Invoices::ResolveCreditPurchasePaymentJob).with(invoice, :failed)
        perform_enqueued_jobs(only: Invoices::ResolveCreditPurchasePaymentJob)
        perform_enqueued_jobs(only: SendWebhookJob)

        expect(invoice.reload).to be_payment_succeeded
        expect(entry.reload).to be_settled
        expect(wallet.reload.balance_cents).to eq(entry.credit_amount_cents)
        expect(organization.webhooks.where(object_id: entry.id).pluck(:webhook_type)).to eq(["contract_wallet_transaction.updated"])
      end
    end
  end

  context "when paying the invoice directly" do
    let(:payable) { invoice }

    include_examples "a failed top-up"
  end

  context "when paying through a payment request" do
    let(:payable) { create(:payment_request, organization:, customer:, amount_cents: 5000, amount_currency: "USD", invoices: [invoice]) }

    include_examples "a failed top-up"
  end
end

RSpec.shared_examples "a failed payment request with a credit purchase" do |refused:|
  let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let(:customer) { create(:customer, organization:, currency: "USD") }
  let(:invoice_1) do
    create(:invoice, :credit_purchase, organization:, customer:, total_amount_cents: 200, currency: "USD",
      status: :finalized, payment_status: :pending)
  end
  let(:wallet) { create(:catalog_wallet, organization:, customer:, currency: "USD") }
  let(:entry) do
    create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, invoice: invoice_1,
      invoice_requires_successful_payment: false, purchase_amount_cents: 200)
  end

  before { entry }

  it "distinguishes refusals from other failures" do
    expect(result).to be_success
    expect(invoice_1.reload.credit_purchase_payment_refused?).to eq(refused)
    expect(invoice_2.reload).not_to be_credit_purchase_payment_refused

    perform_enqueued_jobs(only: Invoices::ResolveCreditPurchasePaymentJob)
    perform_enqueued_jobs(only: SendWebhookJob)

    expect(entry.reload).to be_failed
    expected = ["contract_wallet_transaction.updated"]
    expected << "contract_wallet_transaction.payment_failure" if refused
    expect(organization.webhooks.where(object_id: entry.id).pluck(:webhook_type)).to match_array(expected)
  end
end
