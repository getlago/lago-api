# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::Entitlement::FeatureResolver, :premium do
  subject { execute_query(query:, variables:) }

  let_it_be(:organization) { create_default(:organization) }
  let(:required_permission) { "features:view" }
  let(:query) do
    <<~GQL
      query($featureId: ID!) {
        feature(id: $featureId) {
          id
          code
          name
          description
          privileges {
            id
            code
            name
            valueType
            config { selectOptions }
          }
          createdAt
        }
      }
    GQL
  end
  let(:variables) { {featureId: feature.id} }
  let(:feature) { create(:feature, organization:) }

  before do
    feature
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "features:view"

  it "returns a single feature" do
    privilege = create(:privilege, feature:, value_type: "boolean")

    result = subject

    feature_response = result["data"]["feature"]

    expect(feature_response["id"]).to eq(feature.id)
    expect(feature_response["code"]).to eq(feature.code)
    expect(feature_response["name"]).to eq(feature.name)
    expect(feature_response["description"]).to eq(feature.description)
    expect(feature_response["createdAt"]).to be_present
    expect(feature_response["privileges"].count).to eq(1)
    expect(feature_response["privileges"].first["id"]).to eq(privilege.id)
    expect(feature_response["privileges"].first["code"]).to eq(privilege.code)
    expect(feature_response["privileges"].first["valueType"]).to eq(privilege.value_type)
    expect(feature_response["privileges"].first["config"]).to eq({"selectOptions" => nil})
  end

  describe "attachedToPlanOrContract" do
    let(:query) do
      <<~GQL
        query($featureId: ID!) {
          feature(id: $featureId) { attachedToPlanOrContract }
        }
      GQL
    end

    let(:attached) { subject["data"]["feature"]["attachedToPlanOrContract"] }

    it "is false when no entitlement references the feature" do
      expect(attached).to be(false)
    end

    it "is true when a plan entitlement references the feature" do
      create(:entitlement, feature:, plan: create(:plan, organization:))

      expect(attached).to be(true)
    end

    it "is true when a catalog plan entitlement references the feature" do
      create(:entitlement, :catalog_plan, feature:)

      expect(attached).to be(true)
    end

    it "is true when an entitlement of a non-canceled contract references the feature" do
      create(:entitlement, :contract, feature:)

      expect(attached).to be(true)
    end

    it "is false when only an entitlement of a canceled contract references the feature" do
      create(:entitlement, feature:, plan: nil, contract: create(:contract, :canceled, organization:))

      expect(attached).to be(false)
    end

    it "is false when only a subscription entitlement override references the feature" do
      create(:entitlement, :subscription, feature:)

      expect(attached).to be(false)
    end

    it "is false when the plan and contract entitlements are discarded" do
      create(:entitlement, feature:, plan: create(:plan, organization:)).discard!
      create(:entitlement, :contract, feature:).discard!

      expect(attached).to be(false)
    end
  end

  context "when feature is not found" do
    let(:variables) { {featureId: "invalid"} }

    it "returns an error" do
      expect_graphql_error(result: subject, message: "Resource not found")
    end
  end
end
