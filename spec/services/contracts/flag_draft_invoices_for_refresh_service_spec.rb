# frozen_string_literal: true

require "rails_helper"

RSpec.describe Contracts::FlagDraftInvoicesForRefreshService do
  subject(:result) { described_class.call(contract:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:contract) { create(:contract, organization:, customer:) }

  let(:invoice) { create(:invoice, :draft, organization:, customer:, updated_at: 1.day.ago) }

  before { create_contract_fee(invoice, contract) }

  def create_contract_fee(invoice, contract)
    contract_rate_card = create(:contract_rate_card, organization: contract.organization, contract:)
    rate_card_rate = create(:rate_card_rate, organization: contract.organization, rate_card: contract_rate_card.rate_card)
    create(:product_fee, organization: contract.organization, invoice:, contract:, contract_rate_card:, rate_card_rate:)
  end

  def invoice_queries(prefix)
    statements = []
    subscriber = ->(*, payload) { statements << payload[:sql] if payload[:sql].start_with?(prefix) }
    ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") { yield }
    statements
  end

  it "flags the draft invoices carrying the contract's fees without touching updated_at" do
    expect { result }.to change { invoice.reload.ready_to_be_refreshed }.from(false).to(true)
      .and not_change { invoice.reload.updated_at }
    expect(result).to be_success
  end

  it "reads the drafts of the contract's customer only" do
    selects = invoice_queries('SELECT "invoices"."id" FROM "invoices"') { result }

    expect(selects.sole).to include('"invoices"."customer_id" =')
  end

  context "when a draft carries the fees of another contract" do
    let(:other_invoice) { create(:invoice, :draft, organization:, customer:) }

    before { create_contract_fee(other_invoice, create(:contract, organization:, customer:)) }

    it "does not flag it" do
      expect(result).to be_success
      expect(invoice.reload.ready_to_be_refreshed).to be(true)
      expect(other_invoice.reload.ready_to_be_refreshed).to be(false)
    end
  end

  context "with more drafts than the batch size" do
    let(:second_invoice) { create(:invoice, :draft, organization:, customer:) }

    before do
      stub_const("#{described_class}::BATCH_SIZE", 1)
      create_contract_fee(second_invoice, contract)
    end

    it "flags all of them, one UPDATE per batch" do
      expect(invoice_queries('UPDATE "invoices"') { result }.size).to eq(2)
      expect([invoice, second_invoice].map { it.reload.ready_to_be_refreshed }).to all(be(true))
    end
  end

  context "when the draft invoice is already flagged" do
    before { invoice.update!(ready_to_be_refreshed: true) }

    # A refresh in progress clears the flag in its own transaction: skipping drafts read as flagged
    # would miss it, so they are written again.
    it "writes it again" do
      expect(invoice_queries('UPDATE "invoices"') { result }.size).to eq(1)
      expect(invoice.reload.ready_to_be_refreshed).to be(true)
    end
  end

  context "when the invoice is finalized" do
    let(:invoice) { create(:invoice, organization:, customer:, status: :finalized) }

    it "does not flag it" do
      expect(result).to be_success
      expect(invoice.reload.ready_to_be_refreshed).to be(false)
    end
  end

  context "when the contract is nil" do
    subject(:result) { described_class.call(contract: nil) }

    it "fails with contract_not_found" do
      expect(result).not_to be_success
      expect(result.error.error_code).to eq("contract_not_found")
    end
  end
end
