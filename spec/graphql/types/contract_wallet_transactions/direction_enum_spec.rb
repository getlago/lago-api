# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::ContractWalletTransactions::DirectionEnum do
  it "enumerizes the contract wallet transaction directions" do
    expect(described_class.graphql_name).to eq("ContractWalletTransactionDirectionEnum")
    expect(described_class.values.keys).to match_array(%w[inbound outbound])
  end
end
