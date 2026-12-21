# frozen_string_literal: true

require "rails_helper"

RSpec.describe RecurringAggregationSnapshots::DeleteInvoiceTerminatedContractsService do
  subject(:result) { described_class.call(invoice:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:product) { create(:product, organization:) }
  let(:invoice) { create(:invoice, organization:, customer:, invoice_type: :contract, status: :finalized) }
  let(:terminated_contract) { create(:contract, :terminated, organization:, customer:) }
  let(:active_contract) { create(:contract, organization:, customer:) }
  let(:active_snapshot) { create(:contract_recurring_aggregation_snapshot, organization:, contract: active_contract, product:) }

  def bill_on_invoice(contract)
    contract_rate_card = create(:contract_rate_card, organization:, contract:)
    contract_rate_card.update!(next_billing_at: nil)
    create(:billing_operation, organization:, customer:, contract_rate_card:, invoice:,
      action_type: "close_metered_arrears", processed_at: Time.current)
  end

  before do
    bill_on_invoice(terminated_contract)
    bill_on_invoice(active_contract)
    create(:contract_recurring_aggregation_snapshot, organization:, contract: terminated_contract, product:)
    active_snapshot
  end

  it "deletes the snapshots of the invoice's terminated contracts only" do
    expect(result).to be_success

    expect(ContractRecurringAggregationSnapshot.all).to eq([active_snapshot])
  end

  context "with a subscription invoice" do
    let(:invoice) { create(:invoice, organization:, customer:, invoice_type: :subscription, status: :finalized) }

    it "deletes nothing" do
      expect(result).to be_success

      expect(ContractRecurringAggregationSnapshot.count).to eq(2)
    end
  end
end
