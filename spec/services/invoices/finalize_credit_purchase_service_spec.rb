# frozen_string_literal: true

require "rails_helper"

describe Invoices::FinalizeCreditPurchaseService do
  subject(:result) { described_class.call(invoice:) }

  let(:organization) { create(:organization) }
  let(:billing_entity) { organization.default_billing_entity }
  let(:customer) { create(:customer, organization:) }
  let(:wallet) { create(:catalog_wallet, organization:, customer:, balance_cents: 5_000) }
  let(:invoice_status) { :open }
  let(:payment_status) { :succeeded }
  let(:tax_status) { nil }
  let(:invoice) do
    create(
      :invoice,
      :credit_purchase,
      organization:,
      billing_entity:,
      customer:,
      status: invoice_status,
      payment_status:,
      tax_status:,
      issuing_date: Date.new(2026, 11, 29),
      payment_due_date: Date.new(2026, 12, 9),
      fees_amount_cents: 8_000,
      sub_total_excluding_taxes_amount_cents: 8_000,
      sub_total_including_taxes_amount_cents: 8_000,
      total_amount_cents: 8_000
    )
  end
  let(:invoice_requires_successful_payment) { true }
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
  let(:fee) { create(:credit_purchase_fee, organization:, invoice:, wallet_transaction:, amount_cents: 8_000) }
  let(:payment) { nil }

  around { |test| travel_to(Time.zone.parse("2026-12-02 10:00:00")) { test.run } }

  before do
    fee
    payment
  end

  shared_examples "an untouched purchase" do
    it "changes nothing" do
      expect { result }
        .to not_change { invoice.reload.attributes }
        .and not_change { wallet_transaction.reload.attributes }
        .and not_change { wallet.reload.balance_cents }
        .and not_have_enqueued_job

      expect(result).to be_success
      expect(result.invoice).to eq(invoice)
    end
  end

  shared_examples "a finalized purchase" do
    it "finalizes the invoice with a real number without moving its dates" do
      result

      expect(invoice.reload).to have_attributes(
        status: "finalized",
        finalized_at: Time.current,
        issuing_date: Date.new(2026, 11, 29),
        payment_due_date: Date.new(2026, 12, 9)
      )
      expect(invoice.number).not_to end_with("-DRAFT")
      expect(invoice.sequential_id).to be_present
    end

    it "settles the entry" do
      expect { result }.to change { wallet.reload.balance_cents }.from(5_000).to(15_000)

      expect(wallet_transaction.reload).to have_attributes(
        status: "settled",
        settled_at: Time.current,
        failed_at: nil,
        remaining_credit_amount_cents: 10_000
      )
    end

    it "sends invoice.paid_credit_added once the transaction commits" do
      expect { result }
        .to have_enqueued_job_after_commit(SendWebhookJob).exactly(:once).with("invoice.paid_credit_added", invoice)

      expect(Utils::ActivityLog).to have_produced("invoice.paid_credit_added").after_commit.with(invoice)
    end

    it "generates the documents once the transaction commits" do
      expect { result }
        .to have_enqueued_job_after_commit(Invoices::GenerateDocumentsJob).exactly(:once).with(invoice:, notify: false)
    end

    it "sends neither invoice.created nor an accounting sync" do
      expect { result }
        .to not_have_enqueued_job(SendWebhookJob).with("invoice.created", anything)
        .and not_have_enqueued_job(Integrations::Aggregator::Invoices::CreateJob)
        .and not_have_enqueued_job(Integrations::Aggregator::Taxes::Invoices::CreateJob)
        .and not_have_enqueued_job(Integrations::Aggregator::Invoices::Hubspot::CreateJob)
    end

    it "returns the invoice" do
      expect(result).to be_success
      expect(result.invoice).to eq(invoice)
    end
  end

  it_behaves_like "a finalized purchase"

  context "when the purchase was already finalized by an earlier call" do
    before { described_class.call!(invoice: Invoice.find(invoice.id)) }

    it_behaves_like "an untouched purchase"
  end

  context "with a premium license", :premium do
    it "notifies the customer with the documents" do
      expect { result }
        .to have_enqueued_job_after_commit(Invoices::GenerateDocumentsJob).exactly(:once).with(invoice:, notify: true)
    end

    context "when the billing entity does not email finalized invoices" do
      let(:billing_entity) { create(:billing_entity, organization:, email_settings: []) }

      it "does not notify the customer" do
        expect { result }
          .to have_enqueued_job_after_commit(Invoices::GenerateDocumentsJob).exactly(:once).with(invoice:, notify: false)
      end
    end
  end

  context "when the customer is linked to HubSpot" do
    let(:hubspot_integration) { create(:hubspot_integration, organization:) }

    before { create(:hubspot_customer, integration: hubspot_integration, customer:) }

    it "syncs the invoice to HubSpot" do
      expect { result }
        .to have_enqueued_job_after_commit(Integrations::Aggregator::Invoices::Hubspot::CreateJob).exactly(:once).with(invoice:)
    end
  end

  context "when the purchase was closed by a refused payment" do
    let(:invoice_status) { :closed }
    let(:wallet_transaction) do
      create(
        :catalog_wallet_transaction,
        :failed,
        organization:,
        catalog_wallet: wallet,
        invoice:,
        purchase_amount_cents: 8_000,
        credit_amount_cents: 10_000,
        failed_at: 1.day.ago
      )
    end

    it_behaves_like "a finalized purchase"

    context "when its payment did not succeed" do
      let(:payment_status) { :failed }

      it_behaves_like "an untouched purchase"
    end
  end

  context "when the purchase is closed with a pending entry" do
    let(:invoice_status) { :closed }

    it_behaves_like "an untouched purchase"
  end

  context "when the payment is still pending" do
    let(:payment_status) { :pending }

    it_behaves_like "an untouched purchase"
  end

  context "when the taxes are pending" do
    let(:tax_status) { :pending }

    it_behaves_like "an untouched purchase"
  end

  context "when the entry is already settled" do
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, invoice:, purchase_amount_cents: 8_000, credit_amount_cents: 10_000)
    end

    it_behaves_like "an untouched purchase"
  end

  context "when the purchase is open with a failed entry" do
    let(:wallet_transaction) do
      create(
        :catalog_wallet_transaction,
        :failed,
        organization:,
        catalog_wallet: wallet,
        invoice:,
        purchase_amount_cents: 8_000,
        credit_amount_cents: 10_000,
        failed_at: 1.day.ago
      )
    end

    it_behaves_like "an untouched purchase"
  end

  context "when the invoice is voided" do
    let(:invoice_status) { :voided }

    it_behaves_like "an untouched purchase"
  end

  context "when the invoice is finalized" do
    let(:invoice_status) { :finalized }

    it_behaves_like "an untouched purchase"
  end

  context "without an entry" do
    let(:wallet_transaction) { nil }
    let(:fee) { nil }

    it "fails with not found" do
      expect { result }.not_to change { invoice.reload.status }.from("open")

      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.resource).to eq("wallet_transaction")
    end
  end

  context "when settling the entry raises" do
    before do
      allow(CatalogWallets::Ledger::SettleService).to receive(:call!).and_raise(ActiveRecord::RecordInvalid)
    end

    it "rolls everything back" do
      expect { result }
        .to raise_error(ActiveRecord::RecordInvalid)
        .and not_have_enqueued_job(SendWebhookJob)

      expect(invoice.reload).to have_attributes(status: "open", number: end_with("-DRAFT"))
      expect(wallet_transaction.reload).to be_pending
    end
  end

  context "when the row locks are recorded" do
    subject(:lock_statements) do
      statements = []
      collect = ->(*, payload) { statements << payload[:sql] if lock_patterns.any? { payload[:sql].match?(it) } }
      ActiveSupport::Notifications.subscribed(collect, "sql.active_record") { result }
      statements
    end

    let(:lock_patterns) do
      [
        /FROM "catalog_wallets".*FOR NO KEY UPDATE/,
        /FROM "catalog_wallet_transactions".*FOR NO KEY UPDATE/,
        /FROM "invoices".*FOR UPDATE/
      ]
    end

    # The ledger locks the wallet and the entry again under the invoice lock, so the first lock of each counts.
    it "locks the wallet, the entry, then the invoice" do
      wallet_index, entry_index, invoice_index = lock_patterns.map do |pattern|
        lock_statements.index { it.match?(pattern) }
      end

      expect([wallet_index, entry_index, invoice_index]).to all(be_an(Integer))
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
      expect(invoice.reload.status).to eq("open")
      expect(wallet_transaction.reload).to be_pending
    end
  end
end
