# frozen_string_literal: true

require "rails_helper"

describe Invoices::CloseCreditPurchaseService do
  subject(:result) { described_class.call(invoice:, error_code: "invalidAddress", error_message: "Address is not valid") }

  let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let(:customer) { create(:customer, organization:) }
  let(:wallet) { create(:catalog_wallet, organization:, customer:, balance_cents: 5_000) }
  let(:invoice_status) { :open }
  let(:tax_status) { :pending }
  let(:invoice_requires_successful_payment) { true }
  let(:invoice) do
    create(:invoice, :credit_purchase, organization:, customer:, status: invoice_status, tax_status:)
  end
  let(:wallet_transaction) do
    create(
      :catalog_wallet_transaction,
      :pending,
      organization:,
      catalog_wallet: wallet,
      invoice:,
      invoice_requires_successful_payment:,
      purchase_amount_cents: 8_000,
      credit_amount_cents: 10_000
    )
  end

  before { wallet_transaction }

  shared_examples "an untouched purchase" do
    it "changes nothing" do
      expect { result }
        .to not_change { invoice.reload.attributes }
        .and not_change { wallet_transaction.reload.attributes }
        .and not_change(ErrorDetail, :count)

      expect(result).to be_success
      expect(result.invoice).to eq(invoice)
    end
  end

  it "closes the invoice and fails the entry" do
    freeze_time do
      expect { result }.not_to change { wallet.reload.balance_cents }.from(5_000)

      expect(result).to be_success
      expect(result.invoice).to eq(invoice)
      expect(invoice.reload).to have_attributes(status: "closed", tax_status: "failed")
      expect(wallet_transaction.reload).to have_attributes(status: "failed", failed_at: Time.current, settled_at: nil)
      expect(invoice.error_details.tax_error.map(&:details)).to eq(
        [{"tax_error" => "invalidAddress", "tax_error_message" => "Address is not valid"}]
      )
      expect(customer.error_details.tax_error).to be_empty
    end
  end

  context "when the purchase is finalized before its payment" do
    let(:invoice_requires_successful_payment) { false }

    it "keeps the invoice visible as failed and fails the entry" do
      expect { result }.not_to change { wallet.reload.balance_cents }.from(5_000)

      expect(result).to be_success
      expect(invoice.reload).to have_attributes(status: "failed", tax_status: "failed")
      expect(invoice).to be_visible
      expect(wallet_transaction.reload).to have_attributes(status: "failed", invoice_id: invoice.id)
      expect(invoice.error_details.tax_error.map(&:details)).to eq(
        [{"tax_error" => "invalidAddress", "tax_error_message" => "Address is not valid"}]
      )
    end
  end

  context "when the provider cannot resolve the customer's address" do
    subject(:result) { described_class.call(invoice:, error_code:, error_message:) }

    let(:error_code) { Integrations::Aggregator::Taxes::BaseService::CUSTOMER_ADDRESS_INVALID }
    let(:error_message) { "Service failure" }

    it "closes the purchase and records a tax error on the customer" do
      expect(result).to be_success
      expect(invoice.reload).to have_attributes(status: "closed", tax_status: "failed")
      expect(wallet_transaction.reload).to be_failed
      expect(customer.error_details.tax_error.sole).to have_attributes(
        organization:,
        details: {"tax_error" => "customerAddressCouldNotResolve", "tax_error_message" => "Service failure"}
      )
    end

    context "when the code comes in the message" do
      let(:error_code) { "validationError" }
      let(:error_message) { "customerAddressCouldNotResolve: Customer address could not resolve" }

      it "records a tax error on the customer" do
        expect { result }.to change { customer.error_details.tax_error.count }.from(0).to(1)
      end
    end

    context "when the customer already has a tax error" do
      before { create(:error_detail, owner: customer, organization:, error_code: "tax_error") }

      it "records no second one" do
        expect { result }.not_to change { customer.error_details.tax_error.count }.from(1)
        expect(invoice.reload).to have_attributes(status: "closed", tax_status: "failed")
      end
    end

    context "when the purchase was already closed by an earlier call" do
      before { described_class.call!(invoice: Invoice.find(invoice.id), error_code: "invalidAddress") }

      it "records no tax error on the customer" do
        expect { result }.not_to change { customer.error_details.tax_error.count }.from(0)
      end
    end

    context "when failing the entry raises" do
      before do
        allow(CatalogWallets::Ledger::FailService).to receive(:call!).and_raise(ActiveRecord::RecordInvalid)
      end

      it "rolls the customer's tax error back" do
        expect { result }.to raise_error(ActiveRecord::RecordInvalid)
        expect(customer.error_details.tax_error).to be_empty
      end
    end
  end

  it "reports only the failed entry and requests no payment" do
    expect { result }
      .to have_enqueued_job(SendWebhookJob).with("contract_wallet_transaction.updated", wallet_transaction, anything)
      .and not_have_enqueued_job(Invoices::Payments::CreateJob)
    expect(SendWebhookJob).to have_been_enqueued.once
  end

  context "when the customer is notified" do
    subject(:result) do
      described_class.call(
        invoice:,
        error_code: "tax_provider_unavailable",
        error_message: "Taxes could not be computed for this credit purchase.",
        notify_customer: true
      )
    end

    let(:integration) { create(:anrok_integration, organization:) }
    let(:integration_customer) { create(:anrok_customer, integration:, customer:) }

    before { integration_customer }

    it "sends the tax provider error webhook once" do
      expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).exactly(:once).with(
        "customer.tax_provider_error",
        customer,
        provider: "anrok",
        provider_code: integration.code,
        provider_error: {
          message: "Taxes could not be computed for this credit purchase.",
          error_code: "tax_provider_unavailable"
        }
      )
    end

    context "when the invoice was taxed by another connection than the customer's default" do
      let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
      let(:avalara_integration) { create(:avalara_integration, organization:) }
      # Only one tax link passes validation until several are allowed per customer.
      let(:avalara_customer) do
        build(:avalara_customer, integration: avalara_integration, customer:, is_default: false).tap { it.save!(validate: false) }
      end

      before { create(:invoice_connection, invoice:, category: :tax, payment_provider_customer: nil, integration_customer: avalara_customer) }

      it "names the invoice's tax connection" do
        expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).exactly(:once).with(
          "customer.tax_provider_error",
          customer,
          provider: "avalara",
          provider_code: avalara_integration.code,
          provider_error: {
            message: "Taxes could not be computed for this credit purchase.",
            error_code: "tax_provider_unavailable"
          }
        )
      end
    end

    context "without a tax integration" do
      let(:integration_customer) { nil }

      it "sends the webhook without a provider" do
        expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).exactly(:once).with(
          "customer.tax_provider_error",
          customer,
          provider: nil,
          provider_code: nil,
          provider_error: {
            message: "Taxes could not be computed for this credit purchase.",
            error_code: "tax_provider_unavailable"
          }
        )
      end
    end

    context "when the purchase was already closed by an earlier call" do
      before { described_class.call!(invoice: Invoice.find(invoice.id), error_code: "invalidAddress") }

      it "sends no webhook" do
        expect { result }.not_to have_enqueued_job(SendWebhookJob)
      end
    end
  end

  context "when the invoice has an earlier tax error" do
    let(:earlier_error) { create(:error_detail, owner: invoice, organization:, error_code: "tax_error") }

    before { earlier_error }

    it "replaces it" do
      result

      expect(ErrorDetail.with_discarded.find(earlier_error.id)).to be_discarded
      expect(invoice.error_details.tax_error.map(&:details)).to eq(
        [{"tax_error" => "invalidAddress", "tax_error_message" => "Address is not valid"}]
      )
    end
  end

  context "when the invoice has unsaved changes from the tax attempt" do
    let(:invoice) do
      create(:invoice, :credit_purchase, organization:, customer:, status: invoice_status, tax_status:)
        .tap { it.assign_attributes(taxes_amount_cents: 123) }
    end

    it "closes the purchase and discards the changes" do
      expect(result).to be_success
      expect(invoice.reload).to have_attributes(status: "closed", tax_status: "failed", taxes_amount_cents: 0)
      expect(wallet_transaction.reload).to be_failed
    end
  end

  context "without an error message" do
    subject(:result) { described_class.call(invoice:, error_code: "tax_provider_unavailable") }

    it "stores the code only" do
      result

      expect(invoice.error_details.tax_error.map(&:details)).to eq([{"tax_error" => "tax_provider_unavailable"}])
    end
  end

  context "when the purchase was already closed by an earlier call" do
    before { described_class.call!(invoice: Invoice.find(invoice.id), error_code: "invalidAddress") }

    it_behaves_like "an untouched purchase"
  end

  context "when the taxes succeeded" do
    let(:tax_status) { :succeeded }

    it_behaves_like "an untouched purchase"

    it "keeps the entry pending" do
      result

      expect(wallet_transaction.reload).to be_pending
    end
  end

  context "when the invoice is closed" do
    let(:invoice_status) { :closed }

    it_behaves_like "an untouched purchase"
  end

  context "when the invoice is not a purchase" do
    let(:invoice) do
      create(:invoice, :subscription, organization:, customer:, status: invoice_status, tax_status:)
    end
    let(:wallet_transaction) { create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet) }

    it_behaves_like "an untouched purchase"
  end

  context "without an invoice" do
    subject(:result) { described_class.call(invoice: nil, error_code: "invalidAddress") }

    it "changes nothing" do
      expect { result }
        .to not_change { wallet_transaction.reload.attributes }
        .and not_change(ErrorDetail, :count)

      expect(result).to be_success
      expect(result.invoice).to be_nil
    end
  end

  context "without an entry" do
    let(:wallet_transaction) { nil }

    it "fails with not found" do
      expect { result }.not_to change { invoice.reload.status }.from("open")

      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.resource).to eq("wallet_transaction")
    end
  end

  context "when failing the entry raises" do
    before do
      allow(CatalogWallets::Ledger::FailService).to receive(:call!).and_raise(ActiveRecord::RecordInvalid)
    end

    it "rolls everything back" do
      expect { result }
        .to raise_error(ActiveRecord::RecordInvalid)
        .and not_change(ErrorDetail, :count)

      expect(invoice.reload).to have_attributes(status: "open", tax_status: "pending")
      expect(wallet_transaction.reload).to be_pending
    end
  end

  context "when the locks are recorded" do
    subject(:lock_statements) do
      statements = []
      collect = ->(*, payload) { statements << payload[:sql] if lock_patterns.any? { payload[:sql].match?(it) } }
      ActiveSupport::Notifications.subscribed(collect, "sql.active_record") { result }
      statements
    end

    let(:lock_patterns) do
      [
        /pg_try_advisory_xact_lock/,
        /FROM "catalog_wallets".*FOR NO KEY UPDATE/,
        /FROM "catalog_wallet_transactions".*FOR NO KEY UPDATE/,
        /FROM "invoices".*FOR UPDATE/
      ]
    end

    # The ledger takes the customer lock and locks the wallet and the entry again under the invoice lock,
    # so the first lock of each counts.
    it "takes the customer's wallet lock, then locks the wallet, the entry and the invoice" do
      customer_lock_index, wallet_index, entry_index, invoice_index = lock_patterns.map do |pattern|
        lock_statements.index { it.match?(pattern) }
      end

      expect([customer_lock_index, wallet_index, entry_index, invoice_index]).to all(be_an(Integer))
      expect(customer_lock_index).to be < wallet_index
      expect(wallet_index).to be < entry_index
      expect(entry_index).to be < invoice_index
    end
  end

  context "when the customer's wallet lock is held" do
    before { stub_const("Customers::LockService::ACQUIRE_LOCK_TIMEOUT", 0.seconds) }

    around do |test|
      with_advisory_lock("customer-#{customer.id}-catalog_wallet", lock_released_after: 2.seconds) do
        test.run
      end
    end

    it "raises a lock error" do
      expect { result }.to raise_error(BaseLockService::FailedToAcquireLock)
      expect(invoice.reload).to have_attributes(status: "open", tax_status: "pending")
      expect(wallet_transaction.reload).to be_pending
    end
  end
end
