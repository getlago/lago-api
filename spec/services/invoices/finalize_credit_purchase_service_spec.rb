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

  shared_examples "a settled entry" do
    it "settles the entry" do
      expect { result }.to change { wallet.reload.balance_cents }.from(5_000).to(15_000) # 5_000 + the 10_000 credits

      expect(wallet_transaction.reload).to have_attributes(
        status: "settled",
        settled_at: Time.current,
        failed_at: nil,
        remaining_credit_amount_cents: 10_000
      )
    end
  end

  it_behaves_like "a finalized purchase"
  it_behaves_like "a settled entry"

  context "when the customer has a payment provider" do
    let(:customer) { create(:customer, :with_stripe_payment_provider, organization:) }

    it "requests no payment for the paid purchase" do
      expect { result }.not_to have_enqueued_job(Invoices::Payments::CreateJob)
    end
  end

  it "updates no payment reference and creates no receipt" do
    expect { result }
      .to not_have_enqueued_job(PaymentProviders::UpdatePaymentReferenceJob)
      .and not_have_enqueued_job(PaymentReceipts::CreateJob)
  end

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

  context "when the customer is linked to an accounting integration" do
    let(:sync_invoices) { true }
    let(:netsuite_integration) { create(:netsuite_integration, organization:, sync_invoices:) }

    before { create(:netsuite_customer, integration: netsuite_integration, customer:) }

    it "syncs the invoice to the accounting integration" do
      expect { result }
        .to have_enqueued_job_after_commit(Integrations::Aggregator::Invoices::CreateJob).exactly(:once).with(invoice:)
    end

    context "when the integration does not sync invoices" do
      let(:sync_invoices) { false }

      it "does not sync the invoice" do
        expect { result }.not_to have_enqueued_job(Integrations::Aggregator::Invoices::CreateJob)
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

  context "when the customer is linked to a tax provider" do
    let(:anrok_integration) { create(:anrok_integration, organization:) }
    let(:tax_status) { :succeeded }
    let(:tax_customer_created_at) { 1.day.ago }
    let(:applied_tax) { create(:fee_applied_tax, fee:, tax: nil, tax_code: "provider_tax", amount_cents: 800) }

    before do
      create(:anrok_customer, integration: anrok_integration, customer:, created_at: tax_customer_created_at)
      applied_tax
    end

    it "reports the taxes to the provider" do
      expect { result }
        .to have_enqueued_job_after_commit(Integrations::Aggregator::Taxes::Invoices::CreateJob).exactly(:once).with(invoice:)
    end

    context "when the link was re-created after the purchase was built" do
      let(:tax_customer_created_at) { 1.hour.from_now }

      it "reports the taxes to the provider" do
        expect { result }
          .to have_enqueued_job_after_commit(Integrations::Aggregator::Taxes::Invoices::CreateJob).exactly(:once).with(invoice:)
      end
    end

    context "when the provider taxed the purchase at 0%" do
      let(:applied_tax) { nil }

      it "reports the taxes to the provider" do
        expect { result }
          .to have_enqueued_job_after_commit(Integrations::Aggregator::Taxes::Invoices::CreateJob).exactly(:once).with(invoice:)
      end
    end

    context "when another invoice of the customer carries a Lago tax" do
      let(:other_fee) { create(:fee, invoice: create(:invoice, organization:, customer:)) }

      before { create(:fee_applied_tax, fee: other_fee, tax: create(:tax, organization:)) }

      it "reports the taxes to the provider" do
        expect { result }
          .to have_enqueued_job_after_commit(Integrations::Aggregator::Taxes::Invoices::CreateJob).exactly(:once).with(invoice:)
      end
    end

    context "when Lago taxed the purchase after VIES" do
      let(:tax_customer_created_at) { 1.hour.from_now }
      let(:applied_tax) { create(:fee_applied_tax, fee:, tax: create(:tax, organization:)) }

      it "reports nothing" do
        expect { result }.not_to have_enqueued_job(Integrations::Aggregator::Taxes::Invoices::CreateJob)
      end
    end

    context "when the provider did not tax the purchase" do
      let(:tax_status) { nil }

      it "reports nothing" do
        expect { result }.not_to have_enqueued_job(Integrations::Aggregator::Taxes::Invoices::CreateJob)
      end
    end
  end

  context "when the taxes succeeded without a tax provider link" do
    let(:tax_status) { :succeeded }

    it "reports nothing" do
      expect { result }.not_to have_enqueued_job(Integrations::Aggregator::Taxes::Invoices::CreateJob)
    end
  end

  context "with a succeeded provider payment" do
    let(:payment) do
      create(
        :payment,
        payable: invoice,
        amount_cents: 8_000,
        status: "succeeded",
        payable_payment_status: :succeeded,
        provider_payment_method_data: {"type" => "card", "brand" => "visa", "last4" => "4242"}
      )
    end

    it "updates the payment reference with the number" do
      expect { result }
        .to have_enqueued_job_after_commit(PaymentProviders::UpdatePaymentReferenceJob).exactly(:once).with(payment)
    end

    it "creates no receipt" do
      expect { result }.not_to have_enqueued_job(PaymentReceipts::CreateJob)
    end

    context "when the organization issues receipts", :premium do
      let(:organization) { create(:organization, premium_integrations: %w[issue_receipts]) }

      it "creates the receipt once the transaction commits" do
        expect { result }
          .to have_enqueued_job_after_commit(PaymentReceipts::CreateJob).exactly(:once).with(payment)
      end

      context "when the Stripe card details are not stored yet" do
        let(:payment) do
          create(:payment, payable: invoice, amount_cents: 8_000, status: "succeeded", payable_payment_status: :succeeded)
        end

        it "leaves the receipt to the card details job" do
          expect { result }.not_to have_enqueued_job(PaymentReceipts::CreateJob)
        end
      end

      context "when another provider took the payment" do
        let(:payment) do
          create(
            :payment,
            :gocardless_payment,
            payable: invoice,
            amount_cents: 8_000,
            status: "succeeded",
            payable_payment_status: :succeeded
          )
        end

        it "creates no receipt, as for other invoices" do
          expect { result }.not_to have_enqueued_job(PaymentReceipts::CreateJob)
        end
      end

      context "when a failed payment is newer than the succeeded one" do
        let(:payment) do
          create(
            :payment,
            payable: invoice,
            amount_cents: 8_000,
            status: "succeeded",
            payable_payment_status: :succeeded,
            provider_payment_method_data: {"type" => "card", "brand" => "visa", "last4" => "4242"},
            created_at: 2.hours.ago
          )
        end

        before do
          create(:payment, payable: invoice, amount_cents: 8_000, status: "failed", payable_payment_status: :failed, created_at: 1.hour.ago)
        end

        it "updates the reference of the succeeded payment" do
          expect { result }
            .to have_enqueued_job_after_commit(PaymentProviders::UpdatePaymentReferenceJob).exactly(:once).with(payment)
        end

        it "creates the receipt of the succeeded payment" do
          expect { result }
            .to have_enqueued_job_after_commit(PaymentReceipts::CreateJob).exactly(:once).with(payment)
        end
      end

      context "with two succeeded payments" do
        let(:payment) do
          create(
            :payment,
            payable: invoice,
            amount_cents: 8_000,
            status: "succeeded",
            payable_payment_status: :succeeded,
            provider_payment_method_data: {"type" => "card", "brand" => "visa", "last4" => "4242"},
            created_at: 1.hour.ago
          )
        end

        before do
          create(
            :payment,
            payable: invoice,
            amount_cents: 8_000,
            status: "succeeded",
            payable_payment_status: :succeeded,
            provider_payment_method_data: {"type" => "card", "brand" => "visa", "last4" => "1881"},
            created_at: 2.hours.ago
          )
        end

        it "updates the reference of the newest one" do
          expect { result }
            .to have_enqueued_job_after_commit(PaymentProviders::UpdatePaymentReferenceJob).exactly(:once).with(payment)
        end

        it "creates the receipt of the newest one" do
          expect { result }
            .to have_enqueued_job_after_commit(PaymentReceipts::CreateJob).exactly(:once).with(payment)
        end
      end
    end
  end

  context "with a succeeded manual payment" do
    let(:payment) do
      create(
        :payment,
        payable: invoice,
        payment_type: :manual,
        payment_provider: nil,
        payment_provider_customer: nil,
        provider_payment_id: nil,
        reference: "bank transfer",
        amount_cents: 8_000,
        status: "succeeded",
        payable_payment_status: :succeeded
      )
    end

    it "updates no payment reference" do
      expect { result }.not_to have_enqueued_job(PaymentProviders::UpdatePaymentReferenceJob)
    end

    context "when the organization issues receipts", :premium do
      let(:organization) { create(:organization, premium_integrations: %w[issue_receipts]) }

      it "creates the receipt once the transaction commits" do
        expect { result }
          .to have_enqueued_job_after_commit(PaymentReceipts::CreateJob).exactly(:once).with(payment)
      end
    end
  end

  context "when the organization issues receipts without a succeeded payment", :premium do
    let(:organization) { create(:organization, premium_integrations: %w[issue_receipts]) }

    it "creates no receipt" do
      expect { result }.not_to have_enqueued_job(PaymentReceipts::CreateJob)
    end
  end

  context "when every publish step of a paid purchase runs", :premium do
    let(:organization) { create(:organization, premium_integrations: %w[issue_receipts]) }
    let(:tax_status) { :succeeded }
    let(:payment) do
      create(
        :payment,
        payable: invoice,
        amount_cents: 8_000,
        status: "succeeded",
        payable_payment_status: :succeeded,
        provider_payment_method_data: {"type" => "card", "brand" => "visa", "last4" => "4242"}
      )
    end

    before { create(:anrok_customer, integration: create(:anrok_integration, organization:), customer:) }

    it_behaves_like "publishes an invoice in order", webhook: "invoice.paid_credit_added", steps: [
      SendWebhookJob,
      Utils::ActivityLog,
      Invoices::GenerateDocumentsJob,
      Integrations::Aggregator::Invoices::Hubspot::CreateJob,
      Integrations::Aggregator::Taxes::Invoices::CreateJob,
      PaymentProviders::UpdatePaymentReferenceJob,
      PaymentReceipts::CreateJob
    ] do
      let(:publish_call) { described_class.call(invoice:) }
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
    it_behaves_like "a settled entry"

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

    context "when the entry leaves the payment requirement unset" do
      let(:invoice_requires_successful_payment) { nil }

      it_behaves_like "an untouched purchase"
    end
  end

  context "when the invoice is finalized before its payment" do
    let(:customer) { create(:customer, :with_stripe_payment_provider, organization:) }
    let(:payment_status) { :pending }
    let(:invoice_requires_successful_payment) { false }

    it_behaves_like "a finalized purchase"

    it "leaves the entry pending" do
      expect { result }
        .to not_change { wallet.reload.balance_cents }.from(5_000)
        .and not_change { wallet_transaction.reload.attributes }

      expect(wallet_transaction).to be_pending
    end

    it "requests the payment once the transaction commits" do
      expect { result }
        .to have_enqueued_job_after_commit(Invoices::Payments::CreateJob)
        .exactly(:once)
        .with(invoice:, payment_provider: :stripe, payment_method_params: {})
    end

    # Current behaviour: the payment is requested inside the transaction, so before the other steps.
    # Only its job waits for the commit.
    it_behaves_like "publishes an invoice in order", webhook: "invoice.paid_credit_added", in_transaction: [Invoices::Payments::CreateService], steps: [
      Invoices::Payments::CreateService,
      SendWebhookJob,
      Utils::ActivityLog,
      Invoices::GenerateDocumentsJob,
      Integrations::Aggregator::Invoices::Hubspot::CreateJob
    ] do
      let(:publish_call) { described_class.call(invoice:) }
    end

    context "when the organization issues receipts", :premium do
      let(:organization) { create(:organization, premium_integrations: %w[issue_receipts]) }

      it "updates no payment reference and creates no receipt" do
        expect { result }
          .to not_have_enqueued_job(PaymentProviders::UpdatePaymentReferenceJob)
          .and not_have_enqueued_job(PaymentReceipts::CreateJob)
      end
    end

    context "when the payment succeeded before the finalization" do
      let(:payment_status) { :succeeded }

      it_behaves_like "a finalized purchase"
      it_behaves_like "a settled entry"

      it "requests no payment" do
        expect { result }.not_to have_enqueued_job(Invoices::Payments::CreateJob)
      end
    end

    context "when the taxes are pending" do
      let(:tax_status) { :pending }

      it_behaves_like "an untouched purchase"
    end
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

    it_behaves_like "a settled entry"

    it "leaves the invoice unchanged and enqueues no job" do
      expect { result }
        .to not_change { invoice.reload.attributes }
        .and not_have_enqueued_job

      expect(result).to be_success
      expect(result.invoice).to eq(invoice)
    end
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
