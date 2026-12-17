# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::Entitlement::ContractEntitlementPrivilegeObject do
  subject { described_class }

  it do
    expect(subject.graphql_name).to eq("ContractEntitlementPrivilege")
    expect(subject).to have_field(:code).of_type("String!")
    expect(subject).to have_field(:config).of_type("PrivilegeConfigObject!")
    expect(subject).to have_field(:name).of_type("String")
    expect(subject).to have_field(:value_type).of_type("PrivilegeValueTypeEnum!")
    expect(subject).to have_field(:value).of_type("String")
    expect(subject).to have_field(:plan_value).of_type("String")
    expect(subject).to have_field(:source).of_type("ContractEntitlementSourceEnum!")
  end

  describe "#source" do
    subject(:source) { described_class.authorized_new(privilege, context).source }

    let(:context) { GraphQL::Query.new(LagoApiSchema, "{ __typename }").context }

    context "when the contract sets the value" do
      let(:privilege) { Entitlement::SubscriptionEntitlementPrivilege.new(plan_entitlement_value_id: SecureRandom.uuid, sub_entitlement_value_id: SecureRandom.uuid) }

      it { is_expected.to eq("contract") }
    end

    context "when the value comes from the plan" do
      let(:privilege) { Entitlement::SubscriptionEntitlementPrivilege.new(plan_entitlement_value_id: SecureRandom.uuid, sub_entitlement_value_id: nil) }

      it { is_expected.to eq("plan") }
    end
  end
end
