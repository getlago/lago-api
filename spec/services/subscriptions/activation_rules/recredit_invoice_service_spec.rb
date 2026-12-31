# frozen_string_literal: true

require "rails_helper"

RSpec.describe Subscriptions::ActivationRules::RecreditInvoiceService do
  subject(:result) { described_class.call(invoice:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let(:invoice) { create(:invoice, customer:, organization:, status: :closed) }

  def recredit_jobs
    enqueued_jobs
      .select { [AppliedCoupons::RecreditJob, CreditNotes::RecreditJob, WalletTransactions::RecreditJob].include?(it[:job]) }
      .map { [it[:job], *ActiveJob::Arguments.deserialize(it[:args])] }
  end

  context "when the invoice used credits of every kind" do
    let(:coupon_credits) do
      Array.new(2) { create(:credit, invoice:, organization:, applied_coupon: create(:applied_coupon, customer:, organization:)) }
    end
    let(:credit_note) { create(:credit_note, customer:, organization:, invoice:) }
    let(:credit_note_credit) { create(:credit_note_credit, invoice:, organization:, credit_note:) }
    let(:wallet) { create(:wallet, customer:, organization:) }
    let(:outbound_transaction) do
      create(:wallet_transaction, wallet:, organization:, invoice:, transaction_type: :outbound)
    end
    let(:expected_jobs) do
      [
        # The records of one kind are read in the order of their id.
        *coupon_credits.sort_by(&:id).map { [AppliedCoupons::RecreditJob, it] },
        [CreditNotes::RecreditJob, credit_note_credit],
        [WalletTransactions::RecreditJob, outbound_transaction]
      ]
    end

    before do
      outbound_transaction
      credit_note_credit
      coupon_credits
      # None of these is given back.
      create(:progressive_billing_invoice_credit, invoice:, organization:)
      create(:wallet_transaction, wallet:, organization:, invoice:, transaction_type: :inbound)
      other_invoice = create(:invoice, customer:, organization:)
      create(:wallet_transaction, wallet:, organization:, invoice: other_invoice, transaction_type: :outbound)
    end

    it "recredits the coupons, then the credit notes, then the wallets" do
      expect(result).to be_success
      expect(recredit_jobs).to eq(expected_jobs)
    end

    it "enqueues the jobs after the commit of the caller" do
      ApplicationRecord.transaction do
        result
        expect(recredit_jobs).to eq([])
      end

      expect(recredit_jobs).to eq(expected_jobs)
    end
  end

  context "when the invoice used no credit" do
    it "enqueues no job" do
      expect(result).to be_success
      expect(recredit_jobs).to eq([])
    end
  end
end
