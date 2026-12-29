# frozen_string_literal: true

require "rails_helper"

RSpec.describe RecurringAggregationSnapshots::DeleteTerminatedContractService do
  subject(:result) { described_class.call(contract:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:contract) { create(:contract, :terminated, organization:, customer:) }
  let(:product) { create(:product, organization:) }
  let(:other_contract) { create(:contract, organization:, customer:) }

  let(:other_contract_snapshot) { create(:contract_recurring_aggregation_snapshot, organization:, contract: other_contract, product:) }

  before do
    other_contract_snapshot
    create(:contract_recurring_aggregation_snapshot, organization:, contract:, product:, to_datetime: 2.months.ago)
    create(:contract_recurring_aggregation_snapshot, organization:, contract:, product:, to_datetime: 1.month.ago)
  end

  it "deletes every snapshot of the contract" do
    expect(result).to be_success

    expect(ContractRecurringAggregationSnapshot.all).to eq([other_contract_snapshot])
  end

  context "when the contract billing is not finished" do
    before do
      create(:billing_operation, organization:, customer:, contract_rate_card: create(:contract_rate_card, organization:, contract:))
    end

    it "keeps them" do
      expect(result).to be_success

      expect(ContractRecurringAggregationSnapshot.count).to eq(3)
    end
  end
end
