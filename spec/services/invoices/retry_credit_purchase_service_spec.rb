# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::RetryCreditPurchaseService do
  subject(:result) { described_class.call(invoice:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:contract) { create(:contract, organization:, customer:) }
  let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:, balance_cents: 5_000) }
  let(:invoice_status) { :failed }
  let(:invoice) do
    create(
      :invoice, :credit_purchase,
      organization:, customer:, status: invoice_status, tax_status: :failed,
      issuing_date: Date.new(2026, 12, 1), payment_due_date: Date.new(2026, 12, 31), net_payment_term: 30
    )
  end
  let(:wallet_transaction) do
    create(
      :catalog_wallet_transaction,
      :failed,
      organization:,
      catalog_wallet: wallet,
      invoice:,
      invoice_requires_successful_payment: false,
      purchase_amount_cents: 8_000,
      credit_amount_cents: 10_000
    )
  end

  let(:tax_customer) { create(:anrok_customer, customer:, integration: create(:anrok_integration, organization:)) }

  before do
    tax_customer
    wallet_transaction
    create(:error_detail, owner: invoice, organization:, error_code: "tax_error")
  end

  shared_examples "a refused retry" do |error_class, code|
    it "changes nothing" do
      expect { result }
        .to not_change { invoice.reload.attributes }
        .and not_change { wallet_transaction.reload.attributes }
        .and not_change { wallet.reload.balance_cents }
        .and not_have_enqueued_job(Invoices::ProviderTaxes::PullTaxesAndApplyJob)

      expect(result).to be_failure
      expect(result.error).to be_a(error_class)
      expect(result.error.message).to eq(code)
    end
  end

  it "puts the entry back to pending and hides the invoice while its taxes are computed again" do
    expect { result }
      .to have_enqueued_job_after_commit(Invoices::ProviderTaxes::PullTaxesAndApplyJob).with(invoice:)
      .and not_change { wallet.reload.balance_cents }.from(5_000)

    expect(result).to be_success
    expect(result.invoice).to eq(invoice)
    expect(invoice.reload).to have_attributes(status: "open", tax_status: "pending")
    expect(invoice).to be_invisible
    expect(wallet_transaction.reload).to have_attributes(status: "pending", failed_at: nil, invoice_id: invoice.id)
  end

  it "dates the invoice on the retry day, as its finalization will" do
    travel_to(Time.zone.parse("2026-12-05 10:00:00")) { result }

    expect(invoice.reload).to have_attributes(
      issuing_date: Date.new(2026, 12, 5),
      payment_due_date: Date.new(2027, 1, 4) # 30 days of payment term after the retry day
    )
  end

  context "when the customer's day is not the UTC day" do
    let(:customer) { create(:customer, organization:, timezone: "America/Los_Angeles") }

    it "dates the invoice on the customer's retry day" do
      travel_to(Time.zone.parse("2026-12-05 03:00:00")) { result }

      expect(invoice.reload).to have_attributes(
        issuing_date: Date.new(2026, 12, 4),
        payment_due_date: Date.new(2027, 1, 3)
      )
    end
  end

  context "when the failed tax job has not released its uniqueness lock yet" do
    around do |example|
      ActiveJob::Uniqueness.reset_manager!
      example.run
      Invoices::ProviderTaxes::PullTaxesAndApplyJob.unlock!
      ActiveJob::Uniqueness.test_mode!
    end

    before do
      Invoices::ProviderTaxes::PullTaxesAndApplyJob.perform_later(invoice:)
      ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    end

    it "queues the tax job of the retry" do
      expect { result }.to have_enqueued_job_after_commit(Invoices::ProviderTaxes::PullTaxesAndApplyJob).with(invoice:)

      expect(invoice.reload).to have_attributes(status: "open", tax_status: "pending")
    end
  end

  context "when a second retry runs on a copy loaded before the first" do
    let(:stale_invoice) { Invoice.find(invoice.id) }

    before do
      stale_invoice
      described_class.call!(invoice: Invoice.find(invoice.id))
      ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    end

    it "refuses it" do
      second = described_class.call(invoice: stale_invoice)

      expect(second).to be_failure
      expect(second.error.code).to eq("invalid_status")
      expect(invoice.reload).to have_attributes(status: "open", tax_status: "pending")
      expect(Invoices::ProviderTaxes::PullTaxesAndApplyJob).not_to have_been_enqueued
    end
  end

  context "when the purchase was closed" do
    let(:invoice_status) { :closed }

    it_behaves_like "a refused retry", BaseService::MethodNotAllowedFailure, "invalid_status"
  end

  context "when the entry is pending" do
    let(:wallet_transaction) do
      create(
        :catalog_wallet_transaction,
        :pending,
        organization:,
        catalog_wallet: wallet,
        invoice:,
        invoice_requires_successful_payment: false,
        purchase_amount_cents: 8_000,
        credit_amount_cents: 10_000
      )
    end

    it_behaves_like "a refused retry", BaseService::MethodNotAllowedFailure, "invalid_status"
  end

  context "when the contract is terminated" do
    let(:contract) { create(:contract, :terminated, organization:, customer:) }

    it_behaves_like "a refused retry", BaseService::ForbiddenFailure, "contract_not_active"
  end

  context "when the wallet is terminated" do
    let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:, balance_cents: 5_000, terminated_at: 1.day.ago) }

    it_behaves_like "a refused retry", BaseService::ForbiddenFailure, "wallet_terminated"
  end

  context "when the wallet is deleted" do
    before { wallet.discard! }

    it_behaves_like "a refused retry", BaseService::NotFoundFailure, "contract_wallet_not_found"
  end

  context "when the customer is no longer linked to a tax provider" do
    before { IntegrationCustomers::DestroyService.call!(integration_customer: tax_customer) }

    it_behaves_like "a refused retry", BaseService::ForbiddenFailure, "tax_provider_not_linked"
  end

  context "when the purchase is an automatic top-up" do
    let(:wallet_transaction) do
      create(
        :catalog_wallet_transaction,
        :failed,
        :ongoing_balance,
        organization:,
        catalog_wallet: wallet,
        invoice:,
        invoice_requires_successful_payment: false,
        credit_amount_cents: 10_000
      )
    end

    it "puts the entry back to pending" do
      expect(result).to be_success
      expect(wallet_transaction.reload).to be_pending
    end

    context "when another automatic top-up of the wallet is pending" do
      let(:other_top_up) do
        create(
          :catalog_wallet_transaction,
          :pending,
          :ongoing_balance,
          organization:,
          catalog_wallet: wallet,
          credit_allocation: wallet_transaction.credit_allocation,
          invoice: create(:invoice, :credit_purchase, organization:, customer:, status: :open),
          invoice_requires_successful_payment: false
        )
      end

      before { other_top_up }

      it "puts the entry back to pending next to the other one" do
        expect { result }.to have_enqueued_job_after_commit(Invoices::ProviderTaxes::PullTaxesAndApplyJob).with(invoice:)

        expect(result).to be_success
        expect(invoice.reload).to have_attributes(status: "open", tax_status: "pending")
        expect(wallet.transactions.pending.allocation_type_ongoing_balance).to contain_exactly(wallet_transaction, other_top_up)
      end
    end
  end

  context "when an automatic top-up of the wallet is pending" do
    before do
      create(
        :catalog_wallet_transaction,
        :pending,
        :ongoing_balance,
        organization:,
        catalog_wallet: wallet,
        invoice: create(:invoice, :credit_purchase, organization:, customer:, status: :open),
        invoice_requires_successful_payment: false
      )
    end

    it "retries a manual top-up" do
      expect(result).to be_success
      expect(wallet_transaction.reload).to be_pending
    end
  end

  context "without an entry" do
    let(:wallet_transaction) { nil }

    it "fails with not found" do
      expect(result).to be_failure
      expect(result.error.error_code).to eq("wallet_transaction_not_found")
      expect(invoice.reload).to be_failed
    end
  end

  context "when the locks are recorded" do
    let(:lock_patterns) do
      [
        /FROM "contracts".*FOR NO KEY UPDATE/,
        /pg_try_advisory_xact_lock/,
        /FROM "catalog_wallets".*FOR NO KEY UPDATE/,
        /FROM "catalog_wallet_transactions".*FOR NO KEY UPDATE/,
        /FROM "invoices".*FOR UPDATE/
      ]
    end

    it "locks the contract, then the customer's wallet lock, the wallet, the entry and the invoice" do
      statements = []
      collect = ->(*, payload) { statements << payload[:sql] if lock_patterns.any? { payload[:sql].match?(it) } }
      ActiveSupport::Notifications.subscribed(collect, "sql.active_record") { result }

      indexes = lock_patterns.map { |pattern| statements.index { it.match?(pattern) } }

      expect(indexes).to all(be_an(Integer))
      expect(indexes).to eq(indexes.sort)
    end
  end

  context "when the customer's wallet lock is held" do
    before { stub_const("Customers::LockService::ACQUIRE_LOCK_TIMEOUT", 0.seconds) }

    around do |test|
      with_advisory_lock("customer-#{customer.id}-catalog_wallet", lock_released_after: 2.seconds) do
        test.run
      end
    end

    it "fails without reopening the purchase" do
      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::LockAcquisitionFailure)
      expect(invoice.reload).to be_failed
      expect(wallet_transaction.reload).to be_failed
    end
  end
end
