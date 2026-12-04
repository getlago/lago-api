# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "migrations:prepaid_credit_rounding_correction" do # rubocop:disable RSpec/DescribeClass
  let(:task) { Rake::Task["migrations:prepaid_credit_rounding_correction"] }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:wallet) do
    create(
      :wallet,
      customer:,
      organization:,
      balance_cents: 500,
      credits_balance: 5.0,
      ongoing_balance_cents: 500,
      credits_ongoing_balance: 5.0,
      consumed_amount_cents: 20,
      consumed_credits: 0.2
    )
  end
  let(:invoice) do
    create(
      :invoice,
      customer:,
      organization:,
      status: :finalized,
      payment_status: :succeeded,
      sub_total_including_taxes_amount_cents: 21,
      credit_notes_amount_cents: 0,
      prepaid_credit_amount_cents: 20,
      prepaid_granted_credit_amount_cents: 20,
      prepaid_purchased_credit_amount_cents: nil,
      total_amount_cents: 0,
      total_paid_amount_cents: 0
    )
  end
  let(:inbound) do
    create(
      :wallet_transaction,
      wallet:,
      organization:,
      transaction_type: :inbound,
      transaction_status: :granted,
      amount: 5.2,
      credit_amount: 5.2,
      remaining_amount_cents: 500
    )
  end
  let(:outbound) do
    create(
      :wallet_transaction,
      wallet:,
      organization:,
      invoice:,
      transaction_type: :outbound,
      transaction_status: :invoiced,
      amount: 0.2,
      credit_amount: 0.2
    )
  end

  before do
    create(
      :wallet_transaction_consumption,
      wallet:,
      organization:,
      inbound_wallet_transaction: inbound,
      outbound_wallet_transaction: outbound,
      consumed_amount_cents: 20
    )

    allow(Invoices::GeneratePdfService).to receive(:call)

    Rake.application.rake_require("tasks/migrations/prepaid_credit_rounding_correction")
    Rake::Task.define_task(:environment)
    task.reenable
  end

  around do |example|
    ENV["ORGANIZATION_ID"] = organization.id
    ENV["DRY_RUN"] = "false"
    example.run
  ensure
    ENV["ORGANIZATION_ID"] = nil
    ENV["DRY_RUN"] = nil
  end

  context "when the wallet has unconsumed credit" do
    it "adds the missing cent from the existing credit" do
      expect { task.invoke }.to output(/#{invoice.id}/).to_stdout

      correction = invoice.wallet_transactions.outbound.where.not(id: outbound.id).sole
      expect(correction).to have_attributes(
        wallet_id: wallet.id,
        amount: 0.01,
        credit_amount: 0.01,
        status: "settled",
        transaction_status: "invoiced",
        name: "Rounding correction #{invoice.number}"
      )
      expect(correction.fundings.pluck(:inbound_wallet_transaction_id, :consumed_amount_cents))
        .to eq([[inbound.id, 1]])
      expect(inbound.reload.remaining_amount_cents).to eq(499) # 500 - 1 cent

      expect(wallet.reload).to have_attributes(
        balance_cents: 499,
        credits_balance: 4.99,
        ongoing_balance_cents: 499,
        credits_ongoing_balance: 4.99,
        consumed_amount_cents: 21,
        consumed_credits: 0.21
      )

      expect(invoice.reload).to have_attributes(
        prepaid_credit_amount_cents: 21,
        prepaid_granted_credit_amount_cents: 21,
        prepaid_purchased_credit_amount_cents: nil,
        total_amount_cents: 0,
        payment_status: "succeeded",
        total_paid_amount_cents: 0
      )

      expect(Invoices::GeneratePdfService).to have_received(:call).with(invoice:, context: "admin", notify: false)
      expect(SendWebhookJob).not_to have_been_enqueued
    end
  end
end
