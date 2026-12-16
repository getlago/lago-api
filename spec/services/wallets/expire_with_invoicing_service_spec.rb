# frozen_string_literal: true

require "rails_helper"

RSpec.describe Wallets::ExpireWithInvoicingService, :premium, transaction: false do
  subject(:result) { described_class.call(wallet:) }

  let(:organization) { create(:organization, feature_flags:) }
  let(:feature_flags) { ["invoice_usage_on_wallet_expiration"] }
  let(:plan) { create(:plan, organization:) }
  let(:customer) { create(:customer, organization:) }
  let(:subscription) { create(:subscription, plan:, customer:, started_at: 1.week.ago) }
  let(:invoice_usage_on_expiration) { true }
  let(:balance_cents) { 1000 }

  let(:wallet) do
    create(
      :wallet,
      :with_inbound_transaction,
      customer:,
      balance_cents:,
      credits_balance: balance_cents / 100.0,
      expiration_at: 1.hour.ago,
      invoice_usage_on_expiration:
    )
  end

  let(:billable_metric) { create(:sum_billable_metric, organization:, field_name: "value") }
  let(:charge) { create(:standard_charge, plan:, billable_metric:, properties: {amount: "1"}) }

  let(:event) do
    create(
      :event,
      organization_id: organization.id,
      external_subscription_id: subscription.external_id,
      code: billable_metric.code,
      properties: {billable_metric.field_name => 1},
      timestamp: 2.hours.ago
    )
  end

  before do
    wallet
    charge
    event
  end

  it "invoices the usage with the wallet credits before terminating the wallet" do
    expect(result).to be_success

    invoice = customer.invoices.progressive_billing.sole
    expect(invoice).to have_attributes(fees_amount_cents: 100, prepaid_credit_amount_cents: 100, total_amount_cents: 0)
    expect(wallet.reload).to have_attributes(status: "terminated", balance_cents: 900)
  end

  context "when the wallet does not invoice its usage on expiration" do
    let(:invoice_usage_on_expiration) { false }

    it "terminates the wallet without invoicing" do
      expect(result).to be_success

      expect(customer.invoices).to be_empty
      expect(wallet.reload).to have_attributes(status: "terminated", balance_cents: 1000)
    end
  end

  context "when the feature flag is disabled" do
    let(:feature_flags) { [] }

    it "terminates the wallet without invoicing" do
      expect(result).to be_success

      expect(customer.invoices).to be_empty
      expect(wallet.reload).to have_attributes(status: "terminated", balance_cents: 1000)
    end
  end

  context "without a premium license", premium: false do
    it "terminates the wallet without invoicing" do
      expect(result).to be_success

      expect(customer.invoices).to be_empty
      expect(wallet.reload).to have_attributes(status: "terminated", balance_cents: 1000)
    end
  end

  context "when the wallet has no balance left" do
    let(:balance_cents) { 0 }

    it "invoices the usage before terminating the wallet" do
      expect(result).to be_success

      invoice = customer.invoices.progressive_billing.sole
      expect(invoice).to have_attributes(fees_amount_cents: 100, prepaid_credit_amount_cents: 0, total_amount_cents: 100)
      expect(wallet.reload.status).to eq("terminated")
    end
  end

  context "when several subscriptions are in the wallet currency" do
    let(:balance_cents) { 100 }
    let(:other_subscription) { create(:subscription, plan:, customer:, started_at: 1.week.ago) }

    before do
      create(
        :event,
        organization_id: organization.id,
        external_subscription_id: other_subscription.external_id,
        code: billable_metric.code,
        properties: {billable_metric.field_name => 1},
        timestamp: 2.hours.ago
      )
    end

    it "invoices each subscription, what the wallet does not cover being due" do
      expect(result).to be_success

      invoices = customer.invoices.progressive_billing
      expect(invoices.count).to eq(2)
      expect(invoices.sum(:prepaid_credit_amount_cents)).to eq(100)
      expect(invoices.sum(:total_amount_cents)).to eq(100)
      expect(wallet.reload).to have_attributes(status: "terminated", balance_cents: 0)
    end
  end

  context "when the expiration was pushed back after the job was enqueued" do
    before { wallet.update!(expiration_at: 1.day.from_now) }

    it "neither invoices the usage nor terminates the wallet" do
      expect(result).to be_success

      expect(customer.invoices).to be_empty
      expect(wallet.reload.status).to eq("active")
    end
  end

  context "when the expiration of the wallet was already invoiced" do
    let(:subscription_without_invoice) { create(:subscription, plan:, customer:, started_at: 1.week.ago) }

    before do
      subscription_without_invoice
      invoice = create(:invoice, organization:, customer:, invoice_type: :progressive_billing, status: :failed)
      create(:invoice_subscription, invoice:, subscription:)
      create(:applied_wallet_expiration, wallet:, invoice:)
      allow(Invoices::ProgressiveBilling::WalletExpirationService).to receive(:call).and_call_original
    end

    it "does not compute the usage of any subscription again" do
      expect(result).to be_success

      expect(Invoices::ProgressiveBilling::WalletExpirationService).not_to have_received(:call)
      expect(wallet.reload.status).to eq("active")
    end

    context "when the job retries after an attempt that failed on another subscription" do
      subject(:result) { described_class.call(wallet:, retrying: true) }

      it "only invoices the subscriptions without an expiration invoice" do
        expect(result).to be_success

        expect(Invoices::ProgressiveBilling::WalletExpirationService).to have_received(:call).once
        expect(Invoices::ProgressiveBilling::WalletExpirationService)
          .to have_received(:call).with(wallet:, subscription: subscription_without_invoice)
      end
    end
  end

  context "when the wallet is already terminated" do
    before { wallet.mark_as_terminated! }

    it "does not invoice the usage" do
      expect(result).to be_success

      expect(customer.invoices).to be_empty
    end
  end

  context "when a subscription is in another currency than the wallet" do
    let(:other_subscription) do
      create(:subscription, plan: create(:plan, organization:, amount_currency: "USD"), customer:)
    end

    before do
      other_subscription
      allow(Invoices::ProgressiveBilling::WalletExpirationService).to receive(:call).and_call_original
    end

    it "only invoices the subscriptions in the wallet currency" do
      result

      expect(Invoices::ProgressiveBilling::WalletExpirationService).to have_received(:call).once
      expect(Invoices::ProgressiveBilling::WalletExpirationService).to have_received(:call).with(wallet:, subscription:)
    end
  end

  context "when the usage was already invoiced for this wallet" do
    before do
      allow(Invoices::ProgressiveBilling::WalletExpirationService).to receive(:call)
        .and_return(BaseService::Result.new.fail_with_error!(Idempotency::IdempotencyError.new("already invoiced")))
    end

    it "terminates the wallet" do
      expect(result).to be_success

      expect(wallet.reload.status).to eq("terminated")
    end
  end

  context "when the expiration invoice of the wallet waits for its taxes" do
    before do
      pending_invoice = create(
        :invoice,
        organization:,
        customer:,
        invoice_type: :progressive_billing,
        status: :pending,
        tax_status: :pending
      )
      create(:applied_wallet_expiration, wallet:, invoice: pending_invoice)
    end

    it "keeps the wallet active so the invoice can spend it once its taxes are applied" do
      expect(result).to be_success

      expect(wallet.reload.status).to eq("active")
    end
  end

  context "with top_prio_wallet_stamping on" do
    let(:feature_flags) { ["invoice_usage_on_wallet_expiration", "top_prio_wallet_stamping"] }
    let(:next_wallet) { create(:wallet, customer:, code: "next_wallet", balance_cents: 1000, ongoing_balance_cents: 1000) }

    before do
      next_wallet
      wallet.update!(ongoing_balance_cents: 1000)
      customer.update!(top_wallet_code: wallet.code)
    end

    context "when an unsettled expiration invoice keeps the wallet active" do
      before do
        generating_invoice = create(
          :invoice,
          organization:,
          customer:,
          invoice_type: :progressive_billing,
          status: :generating,
          tax_status: :pending
        )
        create(:applied_wallet_expiration, wallet:, invoice: generating_invoice)
      end

      it "sets the code of the next wallet" do
        expect(result).to be_success

        expect(wallet.reload.status).to eq("active")
        expect(customer.reload.top_wallet_code).to eq("next_wallet")
      end

      it "clears the code when the next wallet has no credit left" do
        next_wallet.update!(ongoing_balance_cents: 0)

        expect(result).to be_success

        expect(wallet.reload.status).to eq("active")
        expect(customer.reload.top_wallet_code).to be_nil
      end
    end

    context "when invoicing the usage fails" do
      before do
        allow(Invoices::ProgressiveBilling::WalletExpirationService).to receive(:call)
          .and_return(BaseService::Result.new.service_failure!(code: "error", message: "error"))
      end

      it "sets the code of the next wallet" do
        expect { result }.to raise_error(BaseService::ServiceFailure)

        expect(wallet.reload.status).to eq("active")
        expect(customer.reload.top_wallet_code).to eq("next_wallet")
      end
    end
  end

  context "when invoicing is disabled while an expiration invoice of the wallet failed" do
    let(:feature_flags) { [] }

    before do
      failed_invoice = create(:invoice, organization:, customer:, invoice_type: :progressive_billing, status: :failed)
      create(:applied_wallet_expiration, wallet:, invoice: failed_invoice)
    end

    it "keeps the wallet active so the retried invoice can spend it" do
      expect(result).to be_success

      expect(customer.invoices.count).to eq(1)
      expect(wallet.reload.status).to eq("active")
    end
  end

  context "when the expiration invoice of the wallet failed" do
    let(:failed_invoice) do
      create(:invoice, organization:, customer:, invoice_type: :progressive_billing, status: :failed)
    end

    before do
      create(:applied_wallet_expiration, wallet:, invoice: failed_invoice)
    end

    it "keeps the wallet active so the retried invoice can spend it" do
      expect(result).to be_success

      expect(wallet.reload.status).to eq("active")
    end
  end

  context "when the failed expiration invoice of the wallet was retried and finalized" do
    let(:retried_invoice) do
      create(:invoice, organization:, customer:, invoice_type: :progressive_billing, status: :finalized)
    end

    before do
      create(:applied_wallet_expiration, wallet:, invoice: retried_invoice)
    end

    it "terminates the wallet" do
      expect(result).to be_success

      expect(wallet.reload.status).to eq("terminated")
    end
  end

  context "when invoicing the usage fails" do
    before do
      allow(Invoices::ProgressiveBilling::WalletExpirationService).to receive(:call)
        .and_return(BaseService::Result.new.service_failure!(code: "error", message: "error"))
    end

    it "raises and keeps the wallet active" do
      expect { result }.to raise_error(BaseService::ServiceFailure)

      expect(wallet.reload.status).to eq("active")
    end
  end
end
