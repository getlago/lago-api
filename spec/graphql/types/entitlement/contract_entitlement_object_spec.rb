# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::Entitlement::ContractEntitlementObject do
  subject { described_class }

  it do
    expect(subject.graphql_name).to eq("ContractEntitlement")
    expect(subject).to have_field(:code).of_type("String!")
    expect(subject).to have_field(:description).of_type("String")
    expect(subject).to have_field(:name).of_type("String!")
    expect(subject).to have_field(:privileges).of_type("[ContractEntitlementPrivilege!]!")
    expect(subject).to have_field(:source).of_type("ContractEntitlementSourceEnum!")
  end

  describe "#source" do
    subject(:source) { described_class.authorized_new(entitlement, context).source }

    let(:context) { GraphQL::Query.new(LagoApiSchema, "{ __typename }").context }

    context "when the plan grants the feature" do
      let(:entitlement) { Entitlement::SubscriptionEntitlement.new(plan_entitlement_id: SecureRandom.uuid, sub_entitlement_id: SecureRandom.uuid) }

      it { is_expected.to eq("plan") }
    end

    context "when only the contract grants the feature" do
      let(:entitlement) { Entitlement::SubscriptionEntitlement.new(plan_entitlement_id: nil, sub_entitlement_id: SecureRandom.uuid) }

      it { is_expected.to eq("contract") }
    end
  end
end
