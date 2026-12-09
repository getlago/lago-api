# frozen_string_literal: true

require "rails_helper"

describe Invoices::ResolveCreditPurchasePaymentService do
  subject(:result) { described_class.call(invoice:, payment_status: outcome) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:wallet) { create(:catalog_wallet, organization:, customer:, balance_cents: 5_000) }
  let(:outcome) { :succeeded }
  let(:invoice_status) { :open }
  let(:payment_status) { :succeeded }
  let(:tax_status) { nil }
  let(:invoice) do
    create(
      :invoice,
      :credit_purchase,
      organization:,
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
  let(:wallet_transaction) do
    create(
      :catalog_wallet_transaction,
      :pending,
      organization:,
      catalog_wallet: wallet,
      invoice:,
      purchase_amount_cents: 8_000,
      credit_amount_cents: 10_000
    )
  end
  let(:fee) { create(:credit_purchase_fee, organization:, invoice:, wallet_transaction:, amount_cents: 8_000) }

  around { |test| travel_to(Time.zone.parse("2026-12-02 10:00:00")) { test.run } }

  before { fee }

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

      expect(result).to be_success
      expect(result.invoice).to eq(invoice)
    end
  end

  context "when the payment of an open purchase succeeded" do
    it_behaves_like "a finalized purchase"

    context "when the success was already resolved" do
      before { described_class.call!(invoice: Invoice.find(invoice.id), payment_status: :succeeded) }

      it_behaves_like "an untouched purchase"
    end
  end

  context "when a refused purchase is paid late" do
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
        failed_at: Time.zone.parse("2026-11-30 08:00:00")
      )
    end

    it_behaves_like "a finalized purchase"
  end

  context "when the payment of a voided purchase succeeded" do
    let(:invoice_status) { :voided }

    it_behaves_like "an untouched purchase"
  end

  context "when the payment of an open purchase failed" do
    let(:outcome) { :failed }
    let(:payment_status) { :failed }

    it "closes the invoice and fails the entry" do
      expect { result }.not_to change { wallet.reload.balance_cents }.from(5_000)

      expect(result).to be_success
      expect(result.invoice).to eq(invoice)
      expect(invoice.reload).to have_attributes(status: "closed", payment_status: "failed", number: end_with("-DRAFT"))
      expect(wallet_transaction.reload).to have_attributes(status: "failed", failed_at: Time.current, settled_at: nil)
    end

    it "sends no webhook" do
      expect { result }.not_to have_enqueued_job(SendWebhookJob)
    end

    context "when the payment succeeded since" do
      subject(:result) { described_class.call(invoice: stale_invoice, payment_status: outcome) }

      let(:payment_status) { :succeeded }
      # The caller's copy still holds the refusal, as a job that loaded the invoice before the success.
      let(:stale_invoice) { Invoice.find(invoice.id).tap { it.payment_status = :failed } }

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

    context "when the purchase has no entry" do
      let(:fee) { nil }

      it "fails with wallet transaction not found" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.error_code).to eq("wallet_transaction_not_found")
      end
    end
  end

  context "when the payment of a finalized purchase failed" do
    let(:outcome) { :failed }
    let(:invoice_status) { :finalized }
    let(:payment_status) { :failed }
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, invoice:, purchase_amount_cents: 8_000, credit_amount_cents: 10_000)
    end

    it_behaves_like "an untouched purchase"

    it "keeps the credit of the settled entry" do
      result

      expect(wallet_transaction.reload).to have_attributes(status: "settled", remaining_credit_amount_cents: 10_000)
    end
  end

  context "when the payment of a closed purchase failed" do
    let(:outcome) { :failed }
    let(:invoice_status) { :closed }
    let(:payment_status) { :failed }
    let(:wallet_transaction) do
      create(:catalog_wallet_transaction, :failed, organization:, catalog_wallet: wallet, invoice:, purchase_amount_cents: 8_000)
    end

    it_behaves_like "an untouched purchase"
  end
end
