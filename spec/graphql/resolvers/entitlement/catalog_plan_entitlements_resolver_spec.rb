# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::Entitlement::CatalogPlanEntitlementsResolver do
  subject(:result) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query:,
      variables: {catalogPlanId: catalog_plan_id, **pagination}
    )
  end

  let(:pagination) { {} }

  let(:required_permission) { "plans:view" }
  let(:membership) { create(:membership) }
  let(:organization) { membership.organization }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:catalog_plan_id) { catalog_plan.id }
  let(:created_at) { Time.zone.parse("2026-09-04T10:00:00Z") }

  let(:query) do
    <<~GQL
      query($catalogPlanId: ID!) {
        catalogPlanEntitlements(catalogPlanId: $catalogPlanId) {
          collection {
            code
            name
            description
            privileges {
              code
              name
              valueType
              value
              config { selectOptions }
            }
          }
        }
      }
    GQL
  end

  before { organization.enable_feature_flag!(:product_catalog) }

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "plans:view"

  it do
    expect(described_class).to accept_argument(:catalog_plan_id).of_type("ID!")
    expect(described_class).to accept_argument(:page).of_type("Int")
    expect(described_class).to accept_argument(:limit).of_type("Int")
  end

  context "when the catalog plan has no entitlements" do
    it "returns an empty list" do
      expect(result.dig("data", "catalogPlanEntitlements", "collection")).to eq([])
    end
  end

  context "when the catalog plan has entitlements" do
    let(:seats) { create(:feature, organization:, code: "seats", name: "Seats", description: "Number of seats") }
    let(:sso) { create(:feature, organization:, code: "sso", name: "SSO", description: nil) }
    let(:storage) { create(:feature, organization:, code: "storage", name: "Storage", description: nil) }
    let(:removed_feature) { create(:feature, organization:, code: "removed") }

    let(:max) { create(:privilege, organization:, feature: seats, code: "max", name: "Max", value_type: "integer", created_at: created_at - 2.days) }
    # Two privileges created at the same time: the tie is broken by privilege id ascending.
    let(:tied_privileges) do
      [
        create(:privilege, organization:, feature: seats, code: "min", value_type: "integer", created_at:),
        create(:privilege, organization:, feature: seats, code: "root", value_type: "boolean", created_at:)
      ].sort_by(&:id)
    end
    let(:discarded_privilege) { create(:privilege, organization:, feature: seats, code: "old", created_at: created_at + 1.day) }
    let(:provider) do
      create(:privilege, organization:, feature: sso, code: "provider", value_type: "select", config: {select_options: %w[okta google]})
    end
    let(:limit) { create(:privilege, organization:, feature: storage, code: "limit", value_type: "integer") }
    let(:removed_privilege) { create(:privilege, organization:, feature: removed_feature, code: "flag") }

    # The seats entitlement is the oldest; sso and storage share a created_at, so their order is by id ascending.
    let(:seats_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: seats, created_at: created_at - 1.day) }
    let(:sso_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: sso, created_at:) }
    let(:storage_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: storage, created_at:) }
    let(:removed_feature_entitlement) do
      create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: removed_feature, created_at: created_at + 1.day)
    end

    let(:seats_json) do
      {
        "code" => "seats",
        "name" => "Seats",
        "description" => "Number of seats",
        "privileges" => tied_privileges.map do |privilege|
          {
            "code" => privilege.code,
            "name" => nil,
            "valueType" => privilege.value_type,
            "value" => (privilege.code == "min") ? "1" : "true",
            "config" => {"selectOptions" => nil}
          }
        end + [
          {"code" => "max", "name" => "Max", "valueType" => "integer", "value" => "50", "config" => {"selectOptions" => nil}}
        ]
      }
    end
    let(:sso_json) do
      {
        "code" => "sso",
        "name" => "SSO",
        "description" => nil,
        "privileges" => [
          {"code" => "provider", "name" => nil, "valueType" => "select", "value" => "okta", "config" => {"selectOptions" => %w[okta google]}}
        ]
      }
    end
    let(:storage_json) do
      {
        "code" => "storage",
        "name" => "Storage",
        "description" => nil,
        "privileges" => [
          {"code" => "limit", "name" => nil, "valueType" => "integer", "value" => "1000", "config" => {"selectOptions" => nil}}
        ]
      }
    end

    before do
      create(:entitlement_value, organization:, entitlement: seats_entitlement, privilege: max, value: 50)
      tied_min, tied_root = tied_privileges.partition { it.code == "min" }.map(&:first)
      create(:entitlement_value, organization:, entitlement: seats_entitlement, privilege: tied_min, value: 1)
      create(:entitlement_value, organization:, entitlement: seats_entitlement, privilege: tied_root, value: true)
      create(:entitlement_value, organization:, entitlement: seats_entitlement, privilege: discarded_privilege, value: "x")
      discarded_privilege.discard!

      create(:entitlement_value, organization:, entitlement: sso_entitlement, privilege: provider, value: "okta")
      create(:entitlement_value, organization:, entitlement: storage_entitlement, privilege: limit, value: 1000)

      create(:entitlement_value, organization:, entitlement: removed_feature_entitlement, privilege: removed_privilege, value: "on")
      removed_feature.discard!
    end

    # In a context of its own: the :bullet hook registers on the group of the example, so it would reach
    # the paging examples, whose pages can leave the values preload unused.
    context "with N+1 query detection" do
      it "returns the entitlements newest first, each with its privileges newest first", :bullet do
        tied_json = [[sso_entitlement, sso_json], [storage_entitlement, storage_json]].sort_by { it.first.id }.map(&:last)

        expect(result.dig("data", "catalogPlanEntitlements", "collection")).to eq(tied_json + [seats_json])
      end
    end

    context "when the query asks for the collection metadata" do
      let(:query) do
        <<~GQL
          query($catalogPlanId: ID!) {
            catalogPlanEntitlements(catalogPlanId: $catalogPlanId) {
              metadata { currentPage totalCount totalPages limitValue }
            }
          }
        GQL
      end

      it "returns one page of the default size" do
        # seats, sso and storage; the entitlement of the discarded feature is left out. 25 is the Kaminari default.
        expect(result.dig("data", "catalogPlanEntitlements", "metadata")).to eq(
          {"currentPage" => 1, "totalCount" => 3, "totalPages" => 1, "limitValue" => 25}
        )
      end
    end

    context "when the query asks for a page" do
      let(:query) do
        <<~GQL
          query($catalogPlanId: ID!, $page: Int, $limit: Int) {
            catalogPlanEntitlements(catalogPlanId: $catalogPlanId, page: $page, limit: $limit) {
              collection { code }
              metadata { currentPage totalCount totalPages limitValue }
            }
          }
        GQL
      end
      let(:pagination) { {page: 2, limit: 2} }
      let(:pages) do
        [1, 2].map do |page|
          execute_graphql(
            current_user: membership.user,
            current_organization: organization,
            permissions: required_permission,
            query:,
            variables: {catalogPlanId: catalog_plan_id, page:, limit: 2}
          ).dig("data", "catalogPlanEntitlements")
        end
      end
      let(:newest_first_codes) { [sso_entitlement, storage_entitlement].sort_by(&:id).map { it.feature.code } + ["seats"] }

      context "with a limit of zero" do
        let(:pagination) { {limit: 0} }

        it "returns a validation error on the limit" do
          expect_unprocessable_entity(result, details: {limit: ["value_is_out_of_range"]})
        end
      end

      it "returns the requested page with its metadata" do
        # 3 entitlements in pages of 2: the second page holds the oldest one
        expect(result["errors"]).to be_nil
        expect(result.dig("data", "catalogPlanEntitlements")).to eq(
          "collection" => [{"code" => "seats"}],
          "metadata" => {"currentPage" => 2, "totalCount" => 3, "totalPages" => 2, "limitValue" => 2}
        )
      end

      it "returns every entitlement once across the pages, newest first" do
        expect(pages.flat_map { |page| page["collection"].map { it["code"] } }).to eq(newest_first_codes)
        expect(pages.map { it["metadata"]["currentPage"] }).to eq([1, 2])
      end
    end

    context "with entitlements of another catalog plan and of a legacy plan" do
      let(:other_feature) { create(:feature, organization:, code: "other") }

      before do
        create(:entitlement, :catalog_plan, organization:, catalog_plan: create(:catalog_plan, organization:), feature: other_feature)
        create(:entitlement, organization:, plan: create(:plan, organization:), feature: other_feature)
      end

      it "returns only the entitlements of the catalog plan" do
        expect(result.dig("data", "catalogPlanEntitlements", "collection").map { it["code"] }).to eq(
          [sso_entitlement, storage_entitlement].sort_by(&:id).map { it.feature.code } + ["seats"]
        )
      end
    end
  end

  context "when a feature of the catalog plan has no name" do
    let(:query) do
      <<~GQL
        query($catalogPlanId: ID!) {
          catalogPlanEntitlements(catalogPlanId: $catalogPlanId) {
            collection { code name }
          }
        }
      GQL
    end

    before do
      create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: create(:feature, organization:, code: "unnamed", name: nil))
      create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: create(:feature, organization:, code: "named", name: "Named"))
    end

    it "returns every entitlement with a null name for the nameless one" do
      expect(result["errors"]).to be_nil
      expect(result.dig("data", "catalogPlanEntitlements", "collection")).to match_array([
        {"code" => "unnamed", "name" => nil},
        {"code" => "named", "name" => "Named"}
      ])
    end
  end

  context "when the catalog plan does not exist" do
    let(:catalog_plan_id) { SecureRandom.uuid }

    it "returns a not found error" do
      expect_graphql_error(result:, message: "not_found", details: {plan: ["not_found"]})
    end
  end

  context "when the catalog plan belongs to another organization" do
    let(:catalog_plan) { create(:catalog_plan) }

    it "returns a not found error" do
      expect_graphql_error(result:, message: "not_found", details: {plan: ["not_found"]})
    end
  end

  context "when the organization is not on the product catalog" do
    before { organization.update!(feature_flags: organization.feature_flags - ["product_catalog"]) }

    it "returns a feature unavailable error" do
      expect(result["errors"].first.dig("extensions", "code")).to eq("feature_unavailable")
    end
  end
end
