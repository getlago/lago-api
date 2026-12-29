# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::Entitlement::SubscriptionEntitlementsResolver, :premium do
  subject { execute_query(query:, variables:) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:user) { create_default(:user) }
  let(:plan) { create(:plan, organization:) }
  let(:customer) { create(:customer) }
  let(:subscription) { create(:subscription, organization:, plan:) }
  let(:required_permission) { "subscriptions:view" }
  let(:query) do
    <<~GQL
      query($subscriptionId: ID!) {
        subscriptionEntitlements(subscriptionId: $subscriptionId) {
          collection {
            code
            name
            description
            privileges {
              code
              name
              valueType
              config { selectOptions }
            }
          }
        }
      }
    GQL
  end

  let(:variables) { {subscriptionId: subscription.id} }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "subscriptions:view"

  it do
    expect(described_class).to accept_argument(:subscription_id).of_type("ID!")
  end

  context "when subscription has no features" do
    it "returns an empty list" do
      result = subject
      expect(result["data"]["subscriptionEntitlements"]["collection"]).to be_empty
    end

    context "when metadata is requested" do
      let(:query) do
        <<~GQL
          query($subscriptionId: ID!) {
            subscriptionEntitlements(subscriptionId: $subscriptionId) {
              collection { code }
              metadata { currentPage totalCount totalPages }
            }
          }
        GQL
      end

      it "returns an empty page" do
        result = subject

        expect(result["errors"]).to be_nil
        expect(result["data"]["subscriptionEntitlements"]["collection"]).to eq([])
        expect(result["data"]["subscriptionEntitlements"]["metadata"]).to eq(
          "currentPage" => 1,
          "totalCount" => 0,
          "totalPages" => 0
        )
      end
    end
  end

  context "when subscription has features" do
    it "returns entitlements" do
      feature = create(:feature, organization:, code: "seats")
      privilege_1 = create(:privilege, feature:, code: "max", value_type: "integer")
      privilege_2 = create(:privilege, feature:, code: "root", value_type: "boolean")
      privilege_3 = create(:privilege, feature:, code: "reset", value_type: "select", config: {select_options: %w[yes no]})

      entitlement = create(:entitlement, feature:, plan:)
      create(:entitlement_value, entitlement:, privilege: privilege_1, value: 10)
      create(:entitlement_value, entitlement:, privilege: privilege_2, value: true)
      create(:entitlement_value, entitlement:, privilege: privilege_3, value: "yes")

      sub_entitlement_1 = create(:entitlement, feature:, plan: nil, subscription:)
      create(:entitlement_value, entitlement: sub_entitlement_1, privilege: privilege_1, value: 99)

      feature_2 = create(:feature, organization:, code: "storage")
      privilege_2_1 = create(:privilege, feature: feature_2, code: "limit", value_type: "integer")
      sub_entitlement_2 = create(:entitlement, feature: feature_2, subscription:, plan: nil)
      create(:entitlement_value, entitlement: sub_entitlement_2, privilege: privilege_2_1, value: 1_000)

      feature_3 = create(:feature, organization:)
      create(:entitlement) { create(:entitlement, organization:, feature: feature_3, plan: create(:plan, organization:)) }

      result = subject
      data = result["data"]["subscriptionEntitlements"]["collection"]
      expect(data.count).to eq(2)

      expect(data).to contain_exactly({
        "code" => "seats",
        "name" => "Feature Name",
        "description" => "Feature Description",
        "privileges" => [
          {
            "code" => "max",
            "name" => nil,
            "valueType" => "integer",
            "config" => {
              "selectOptions" => nil
            }
          },
          {
            "code" => "root",
            "name" => nil,
            "valueType" => "boolean",
            "config" => {
              "selectOptions" => nil
            }
          },
          {
            "code" => "reset",
            "name" => nil,
            "valueType" => "select",
            "config" => {
              "selectOptions" => [
                "yes",
                "no"
              ]
            }
          }
        ]
      }, {
        "code" => "storage",
        "name" => "Feature Name",
        "description" => "Feature Description",
        "privileges" => [
          {
            "code" => "limit",
            "name" => nil,
            "valueType" => "integer",
            "config" => {
              "selectOptions" => nil
            }
          }
        ]
      })
    end

    context "when a feature has no name" do
      let(:query) do
        <<~GQL
          query($subscriptionId: ID!) {
            subscriptionEntitlements(subscriptionId: $subscriptionId) {
              collection { code name }
            }
          }
        GQL
      end

      before do
        create(:entitlement, feature: create(:feature, organization:, code: "unnamed", name: nil), plan:)
        create(:entitlement, feature: create(:feature, organization:, code: "named", name: "Named"), plan:)
      end

      it "returns every entitlement with a null name for the nameless one" do
        result = subject

        expect(result["errors"]).to be_nil
        expect(result["data"]["subscriptionEntitlements"]["collection"]).to contain_exactly(
          {"code" => "unnamed", "name" => nil},
          {"code" => "named", "name" => "Named"}
        )
      end
    end

    context "when metadata is requested" do
      let(:query) do
        <<~GQL
          query($subscriptionId: ID!) {
            subscriptionEntitlements(subscriptionId: $subscriptionId) {
              collection { code }
              metadata { currentPage totalCount totalPages }
            }
          }
        GQL
      end

      before do
        create(:entitlement, feature: create(:feature, organization:, code: "seats"), plan:)
        create(:entitlement, feature: create(:feature, organization:, code: "storage"), plan:)
        create(:entitlement, feature: create(:feature, organization:, code: "api_calls"), plan:)
      end

      it "returns every entitlement on a single page" do
        result = subject

        expect(result["errors"]).to be_nil
        expect(result["data"]["subscriptionEntitlements"]["collection"].map { it["code"] })
          .to match_array(%w[seats storage api_calls])
        expect(result["data"]["subscriptionEntitlements"]["metadata"]).to eq(
          "currentPage" => 1,
          "totalCount" => 3, # one per plan entitlement
          "totalPages" => 1
        )
      end
    end

    context "when there are more entitlements than the default page size" do
      let(:query) do
        <<~GQL
          query($subscriptionId: ID!) {
            subscriptionEntitlements(subscriptionId: $subscriptionId) {
              collection { code }
              metadata { currentPage totalCount totalPages }
            }
          }
        GQL
      end

      before { create_list(:entitlement, 26, plan:) } # one more than Kaminari's default page size of 25

      it "returns more entitlements than the default page size on one page" do
        result = subject

        expect(result["errors"]).to be_nil
        expect(result["data"]["subscriptionEntitlements"]["collection"].size).to eq(26)
        expect(result["data"]["subscriptionEntitlements"]["metadata"]).to eq(
          "currentPage" => 1,
          "totalCount" => 26,
          "totalPages" => 1
        )
      end
    end
  end

  context "when a feature has no name and metadata is requested" do
    let(:query) do
      <<~GQL
        query($subscriptionId: ID!) {
          subscriptionEntitlements(subscriptionId: $subscriptionId) {
            collection { code name }
            metadata { currentPage totalCount totalPages }
          }
        }
      GQL
    end

    before do
      create(:entitlement, feature: create(:feature, organization:, code: "seats", name: nil), plan:)
      create(:entitlement, feature: create(:feature, organization:, code: "storage"), plan:)
    end

    it "returns every entitlement as one page" do
      result = subject

      expect(result["errors"]).to be_nil
      expect(result["data"]["subscriptionEntitlements"]["collection"]).to contain_exactly(
        {"code" => "seats", "name" => nil},
        {"code" => "storage", "name" => "Feature Name"}
      )
      expect(result["data"]["subscriptionEntitlements"]["metadata"]).to eq(
        "currentPage" => 1,
        "totalCount" => 2,
        "totalPages" => 1
      )
    end
  end

  it "does not trigger N+1 queries for privileges", :bullet do
    features = create_list(:feature, 3, organization:)
    features.each do |feature|
      privilege = create(:privilege, feature:)
      entitlement = Entitlement::Entitlement.create(organization:, feature: feature, plan:)
      Entitlement::EntitlementValue.create(organization:, entitlement:, privilege:, value: "val")
    end

    subject
  end
end
