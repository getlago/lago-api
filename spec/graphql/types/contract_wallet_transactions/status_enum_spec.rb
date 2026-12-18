# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::ContractWalletTransactions::StatusEnum do
  it "enumerizes the contract wallet transaction statuses" do
    expect(described_class.graphql_name).to eq("ContractWalletTransactionStatusEnum")
    expect(described_class.values.keys).to match_array(%w[pending settled failed])
  end
end
