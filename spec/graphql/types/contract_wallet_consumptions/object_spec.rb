# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::ContractWalletConsumptions::Object do
  subject { described_class }

  it "has the expected fields with correct types" do
    expect(subject.graphql_name).to eq("ContractWalletConsumption")
    expect(subject.fields.keys).to match_array(
      %w[
        id walletId inboundTransaction outboundTransaction feeId invoiceId currency creditAmountCents creditAmount createdAt
      ]
    )
    expect(subject).to have_field(:id).of_type("ID!")
    expect(subject).to have_field(:wallet_id).of_type("ID!")
    expect(subject).to have_field(:inbound_transaction).of_type("ContractWalletTransaction!")
    expect(subject).to have_field(:outbound_transaction).of_type("ContractWalletTransaction!")
    expect(subject).to have_field(:fee_id).of_type("ID")
    expect(subject).to have_field(:invoice_id).of_type("ID")
    expect(subject).to have_field(:currency).of_type("CurrencyEnum!")
    expect(subject).to have_field(:credit_amount_cents).of_type("BigInt!")
    expect(subject).to have_field(:credit_amount).of_type("String!")
    expect(subject).to have_field(:created_at).of_type("ISO8601DateTime!")
  end

  describe "a consumption" do
    # No field reaches the type until the consumption list query does, so the fields resolve through a schema whose root does.
    consumption_query = Class.new(Types::BaseObject) do
      graphql_name "ContractWalletConsumptionSpecQuery"
      field :consumption, Types::ContractWalletConsumptions::Object
    end
    consumption_schema = Class.new(LagoApiSchema) do
      query(consumption_query)
      use GraphQL::Dataloader
    end
    include GraphQL::Testing::Helpers.for(consumption_schema)

    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:, currency: "USD") }
    let(:contract) { create(:contract, organization:, customer:) }
    let(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "USD") }
    let(:inbound_transaction) { create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet) }
    let(:consumption) { create(:catalog_wallet_consumption, organization:, inbound_transaction:, credit_amount_cents: 1_234) }

    it "reads its wallet, invoice and currency from its entries" do
      expect(run_graphql_field("ContractWalletConsumption.walletId", consumption)).to eq(contract_wallet.id)
      expect(run_graphql_field("ContractWalletConsumption.invoiceId", consumption)).to eq(consumption.outbound_transaction.invoice_id)
      expect(run_graphql_field("ContractWalletConsumption.invoiceId", consumption)).to be_present
      expect(run_graphql_field("ContractWalletConsumption.currency", consumption)).to eq("USD")
      expect(run_graphql_field("ContractWalletConsumption.creditAmount", consumption)).to eq("12.34") # 1_234 / 100
      expect(run_graphql_field("ContractWalletConsumption.inboundTransaction", consumption)).to eq(inbound_transaction)
      expect(run_graphql_field("ContractWalletConsumption.outboundTransaction", consumption)).to eq(consumption.outbound_transaction)
      expect(run_graphql_field("ContractWalletConsumption.feeId", consumption)).to eq(consumption.fee_id)
    end
  end
end
