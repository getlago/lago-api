# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::Entitlement::ContractEntitlementSourceEnum do
  subject { described_class }

  it "defines the plan and contract sources" do
    expect(subject.graphql_name).to eq("ContractEntitlementSourceEnum")
    expect(subject.values.keys).to eq(%w[plan contract])
    expect(subject.values.values.map(&:value)).to eq(%w[plan contract])
  end

  it "types the source of contract entitlements and their privileges in the schema" do
    expect(LagoApiSchema.types["ContractEntitlementSourceEnum"]).to eq(described_class)
    expect(LagoApiSchema.types["ContractEntitlement"].fields["source"].type.to_type_signature)
      .to eq("ContractEntitlementSourceEnum!")
    expect(LagoApiSchema.types["ContractEntitlementPrivilege"].fields["source"].type.to_type_signature)
      .to eq("ContractEntitlementSourceEnum!")
  end
end
