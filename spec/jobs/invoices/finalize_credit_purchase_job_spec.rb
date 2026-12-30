# frozen_string_literal: true

require "rails_helper"

describe Invoices::FinalizeCreditPurchaseJob do
  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, :with_stripe_payment_provider, organization:) }
  let(:wallet) { create(:catalog_wallet, organization:, customer:, balance_cents: 5_000) }
  let(:payment_status) { :pending }
  let(:invoice) do
    create(
      :invoice,
      :credit_purchase,
      :open,
      organization:,
      billing_entity: organization.default_billing_entity,
      customer:,
      payment_status:,
      tax_status: :succeeded,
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
      invoice_requires_successful_payment: false,
      purchase_amount_cents: 8_000,
      credit_amount_cents: 10_000
    )
  end

  before { create(:credit_purchase_fee, organization:, invoice:, wallet_transaction:, amount_cents: 8_000) }

  it_behaves_like "a unique job" do
    let(:job_args) { [invoice] }
  end

  describe "#perform" do
    shared_examples "a purchase finalized by an earlier run" do
      before { described_class.perform_now(invoice) }

      it "changes nothing" do
        expect { described_class.perform_now(Invoice.find(invoice.id)) }
          .to not_change { invoice.reload.attributes }
          .and not_change { wallet_transaction.reload.attributes }
          .and not_change { wallet.reload.balance_cents }
          .and not_have_enqueued_job
      end
    end

    it "finalizes the purchase, leaves the entry pending and requests the payment" do
      expect { described_class.perform_now(invoice) }
        .to have_enqueued_job(Invoices::Payments::CreateJob)
        .with(invoice:, payment_provider: :stripe, payment_method_params: {})
        .exactly(:once)

      expect(invoice.reload).to have_attributes(status: "finalized", payment_status: "pending")
      expect(wallet_transaction.reload).to be_pending
      expect(wallet.reload.balance_cents).to eq(5_000)
    end

    it_behaves_like "a purchase finalized by an earlier run"

    context "when the purchase is paid before the job runs" do
      let(:payment_status) { :succeeded }

      it "finalizes the purchase and settles the entry without requesting a payment" do
        expect { described_class.perform_now(invoice) }.not_to have_enqueued_job(Invoices::Payments::CreateJob)

        expect(invoice.reload).to have_attributes(status: "finalized", payment_status: "succeeded")
        expect(wallet_transaction.reload).to be_settled
        expect(wallet.reload.balance_cents).to eq(15_000) # 5_000 + the 10_000 credits
      end

      it_behaves_like "a purchase finalized by an earlier run"
    end
  end

  describe "retry_on" do
    [
      [BaseLockService::FailedToAcquireLock.new("customer-1-catalog_wallet"), 25],
      [ActiveRecord::StaleObjectError.new("Attempted to update a stale object: Invoice."), 25],
      [ActiveRecord::Deadlocked.new("deadlock detected"), 25],
      [Sequenced::SequenceError.new("Sequenced::SequenceError"), 15]
    ].each do |error, attempts|
      context "when a #{error.class} error is raised" do
        before { allow(Invoices::FinalizeCreditPurchaseService).to receive(:call).and_raise(error) }

        it "retries #{attempts} times" do
          assert_performed_jobs(attempts, only: [described_class]) do
            expect { described_class.perform_later(invoice) }.to raise_error(error.class)
          end
        end
      end
    end
  end
end
