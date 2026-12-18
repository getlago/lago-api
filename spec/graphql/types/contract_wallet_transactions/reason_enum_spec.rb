# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::ContractWalletTransactions::ReasonEnum do
  it "enumerizes the contract wallet transaction reasons" do
    expect(described_class.graphql_name).to eq("ContractWalletTransactionReasonEnum")
    expect(described_class.values.keys).to match_array(%w[top_up credit_allocation invoice_void invoice_application void])
  end
end
