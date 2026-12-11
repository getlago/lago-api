# frozen_string_literal: true

require "rails_helper"

RSpec.describe Api::V2::Contracts::EntitlementsController do
  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:catalog_plan) { create(:catalog_plan, organization:) }
  let_it_be(:feature) { create(:feature, organization:, code: "seats", name: "Seats", description: "Users") }
  let_it_be(:privilege) { create(:privilege, organization:, feature:, code: "max", name: "Max", value_type: "integer", created_at: 3.days.ago) }
  let_it_be(:plan_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature:, created_at: 3.days.ago) }

  let(:contract) { create(:contract, organization:, customer:, catalog_plan:, external_id: "contract-1") }

  before_all { create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege:, value: 50) }

  # An entitlement of the contract, in the v2 contract entitlement shape.
  def contract_entitlement_render(feature_code:, source:, values:, owner: contract)
    {lago_contract_id: owner.id, feature_code:, source:, values:}
  end

  # The seats entitlement of the contract, in the v2 contract entitlement shape.
  def seats(value:, source:, owner: contract)
    contract_entitlement_render(feature_code: "seats", source: "plan", values: [{privilege_code: "max", value:, plan_value: 50, source:}], owner:)
  end

  describe "GET /api/v2/contracts/:external_id/entitlements", :bullet do
    subject(:request) { get_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements", params) }

    let(:external_id) { contract.external_id }
    let(:params) { {} }

    include_examples "requires API permission", "contract", "read"

    it "returns the entitlements of the catalog plan" do
      request

      expect(response).to have_http_status(:success)
      expect(json).to eq(contract_entitlements: [seats(value: 50, source: "plan")])
    end

    context "with an override and a removal on the contract" do
      let(:sso) { create(:feature, organization:, code: "sso", name: "SSO", description: nil) }
      let(:contract_entitlement) { create(:entitlement, :contract, organization:, contract:, feature:) }

      before do
        create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege:, value: 80)
        create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: sso)
        create(:subscription_feature_removal, :contract, organization:, contract:, feature: sso)
      end

      it "merges them as the subscription read does" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(contract_entitlements: [seats(value: 80, source: "contract")])
      end
    end

    context "with a removed catalog plan value" do
      let(:admins) { create(:privilege, organization:, feature:, code: "admins", name: "Admins", value_type: "integer", created_at: 1.day.ago) }
      let(:contract_entitlement) { create(:entitlement, :contract, organization:, contract:, feature:) }
      let(:sso) { create(:feature, organization:, code: "sso", name: "SSO", description: nil) }

      before do
        create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege: admins, value: 3)
        create(:subscription_feature_removal, :contract, organization:, contract:, privilege: admins)
        create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege:, value: 80)
        # A feature removed from the contract stays absent.
        create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: sso)
        create(:subscription_feature_removal, :contract, organization:, contract:, feature: sso)
      end

      it "lists it in its place with a null value, the feature source unchanged" do
        request

        # admins (1 day old) is newer than max (3 days old), so it comes first.
        expect(response).to have_http_status(:success)
        expect(json).to eq(
          contract_entitlements: [
            contract_entitlement_render(feature_code: "seats", source: "plan", values: [
              {privilege_code: "admins", value: nil, plan_value: 3, source: "contract"},
              {privilege_code: "max", value: 80, plan_value: 50, source: "contract"}
            ])
          ]
        )
      end

      context "when a PUT sets the value again" do
        before do
          put_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements/seats/values/admins", {value: 5})
        end

        it "lists the contract value" do
          request

          expect(response).to have_http_status(:success)
          expect(json).to eq(
            contract_entitlements: [
              contract_entitlement_render(feature_code: "seats", source: "plan", values: [
                {privilege_code: "admins", value: 5, plan_value: 3, source: "contract"},
                {privilege_code: "max", value: 80, plan_value: 50, source: "contract"}
              ])
            ]
          )
        end
      end
    end

    context "with a feature that only the contract grants and several privileges" do
      before do
        newer_privilege = create(:privilege, organization:, feature:, code: "admins", name: "Admins", value_type: "integer", created_at: 1.day.ago)
        create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege: newer_privilege, value: 3)
        storage = create(:feature, organization:, code: "storage", name: "Storage", description: nil)
        limit = create(:privilege, organization:, feature: storage, code: "limit", name: "Limit", value_type: "integer")
        contract_entitlement = create(:entitlement, :contract, organization:, contract:, feature: storage, created_at: 1.day.ago)
        create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege: limit, value: 10)
      end

      it "lists the newest entitlement first, and the newest privilege first" do
        request

        expect(response).to have_http_status(:success)
        expect(json[:contract_entitlements].map { it[:feature_code] }).to eq(%w[storage seats])
        expect(json[:contract_entitlements].last[:values].map { it[:privilege_code] }).to eq(%w[admins max])
      end
    end

    context "with a contract without a catalog plan" do
      let(:contract) { create(:contract, organization:, customer:, catalog_plan: nil) }

      it "returns an empty list" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(contract_entitlements: [])
      end

      context "when the contract has its own entitlements" do
        let(:contract_entitlement) { create(:entitlement, :contract, organization:, contract:, feature:) }

        before { create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege:, value: 80) }

        it "returns only them" do
          request

          expect(response).to have_http_status(:success)
          expect(json).to eq(
            contract_entitlements: [
              {
                lago_contract_id: contract.id,
                feature_code: "seats",
                source: "contract",
                values: [{privilege_code: "max", value: 80, plan_value: nil, source: "contract"}]
              }
            ]
          )
        end
      end
    end

    context "with contracts sharing the external id" do
      let(:pending_contract) do
        create(:contract, :pending, organization:, customer:, catalog_plan: nil, external_id: "contract-1", code: "renewal")
      end

      before { pending_contract }

      it "returns a value_is_mandatory error on the contract code" do
        request

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(
          code: "validation_errors",
          details: [{code: "value_is_mandatory", field: "contract_code", meta: {}}]
        )
      end

      context "with the code of one of them" do
        let(:params) { {contract_code: "renewal"} }

        it "reads that one" do
          request

          expect(response).to have_http_status(:success)
          expect(json).to eq(contract_entitlements: [])
        end
      end

      context "with an unknown code" do
        let(:params) { {contract_code: "unknown"} }

        it "returns not found" do
          request

          expect(response).to be_v2_not_found_error("contract")
        end
      end
    end

    context "with an override written with PUT" do
      before do
        put_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements/seats/values/max", {value: 60})
      end

      it "returns it" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(contract_entitlements: [seats(value: 60, source: "contract")])
      end
    end

    context "with an external id containing a dot" do
      let(:contract) { create(:contract, organization:, customer:, catalog_plan:, external_id: "contract.1") }

      it "finds the contract" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(contract_entitlements: [seats(value: 50, source: "plan")])
      end
    end

    context "with an unknown external id" do
      let(:external_id) { "unknown" }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("contract")
      end
    end

    context "with a contract of another organization" do
      let(:contract) { create(:contract, organization: other_organization, customer: create(:customer, organization: other_organization)) }
      let(:other_organization) { create(:organization) }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("contract")
      end
    end

    %w[page per_page limit after].each do |name|
      context "with the #{name} pagination parameter" do
        let(:params) { {name => "1"} }

        it "returns a not_paginated error" do
          request

          expect(response).to have_http_status(:bad_request)
          expect(json).to eq(code: "invalid_pagination_parameter", details: [{code: "not_paginated", field: name, meta: {}}])
        end
      end
    end

    context "without the product catalog", product_catalog: false do
      it "returns feature_unavailable" do
        request

        expect(response).to have_http_status(:forbidden)
        expect(json).to eq(code: "feature_unavailable", details: [])
      end
    end
  end

  describe "GET /api/v2/contracts/:external_id/entitlements/:code" do
    subject(:request) { get_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements/#{feature_code}", params) }

    let(:external_id) { contract.external_id }
    let(:feature_code) { "seats" }
    let(:params) { {} }

    include_examples "requires API permission", "contract", "read"

    it "returns the entitlement of the catalog plan", :bullet do
      request

      expect(response).to have_http_status(:success)
      expect(json).to eq(
        contract_entitlement: {
          lago_contract_id: contract.id,
          feature_code: "seats",
          source: "plan",
          values: [{privilege_code: "max", value: 50, plan_value: 50, source: "plan"}]
        }
      )
    end

    context "with a contract override of a plan feature" do
      let(:contract_entitlement) { create(:entitlement, :contract, organization:, contract:, feature:) }

      before { create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege:, value: 80) }

      it "returns the plan feature with the overridden value" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(
          contract_entitlement: {
            lago_contract_id: contract.id,
            feature_code: "seats",
            source: "plan",
            values: [{privilege_code: "max", value: 80, plan_value: 50, source: "contract"}]
          }
        )
      end
    end

    context "with a removed catalog plan value" do
      before do
        admins = create(:privilege, organization:, feature:, code: "admins", name: "Admins", value_type: "integer", created_at: 1.day.ago)
        create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege: admins, value: 3)
        create(:subscription_feature_removal, :contract, organization:, contract:, privilege: admins)
      end

      it "returns it in its place with a null value", :bullet do
        request

        # admins (1 day old) is newer than max (3 days old), so it comes first.
        expect(response).to have_http_status(:success)
        expect(json).to eq(
          contract_entitlement: {
            lago_contract_id: contract.id,
            feature_code: "seats",
            source: "plan",
            values: [
              {privilege_code: "admins", value: nil, plan_value: 3, source: "contract"},
              {privilege_code: "max", value: 50, plan_value: 50, source: "plan"}
            ]
          }
        )
      end
    end

    context "with a feature that only the contract grants, whose code contains a dot" do
      let(:feature_code) { "storage.v2" }

      before do
        storage = create(:feature, organization:, code: "storage.v2", name: "Storage", description: nil)
        limit = create(:privilege, organization:, feature: storage, code: "limit", name: "Limit", value_type: "integer")
        contract_entitlement = create(:entitlement, :contract, organization:, contract:, feature: storage)
        create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege: limit, value: 10)
      end

      it "returns it with the contract source" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(
          contract_entitlement: {
            lago_contract_id: contract.id,
            feature_code: "storage.v2",
            source: "contract",
            values: [{privilege_code: "limit", value: 10, plan_value: nil, source: "contract"}]
          }
        )
      end
    end

    context "with an external id containing a dot" do
      let(:contract) { create(:contract, organization:, customer:, catalog_plan:, external_id: "contract.1") }

      it "finds the contract" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(
          contract_entitlement: {
            lago_contract_id: contract.id,
            feature_code: "seats",
            source: "plan",
            values: [{privilege_code: "max", value: 50, plan_value: 50, source: "plan"}]
          }
        )
      end
    end

    context "with an unknown feature code" do
      let(:feature_code) { "unknown" }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("feature")
      end
    end

    context "with a feature the contract is never granted" do
      let(:feature_code) { "sso" }

      before { create(:feature, organization:, code: "sso", name: "SSO", description: nil) }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("feature")
      end
    end

    context "with a plan feature removed from the contract" do
      before { create(:subscription_feature_removal, :contract, organization:, contract:, feature:) }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("feature")
      end
    end

    context "with a feature code of another organization" do
      let(:contract) { create(:contract, organization:, customer:, catalog_plan: nil, external_id: "contract-1") }
      let(:feature_code) { "sso" }

      before do
        other_organization = create(:organization)
        other_feature = create(:feature, organization: other_organization, code: "sso", name: "SSO", description: nil)
        # The entitlement row is the contract's, so only the organization-scoped feature lookup refuses it.
        create(:entitlement, :contract, organization:, contract:, feature: other_feature)
      end

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("feature")
      end
    end

    context "with a discarded feature" do
      let(:feature_code) { "sso" }

      before do
        sso = create(:feature, organization:, code: "sso", name: "SSO", description: nil)
        create(:entitlement, :contract, organization:, contract:, feature: sso)
        sso.discard!
      end

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("feature")
      end
    end

    context "with contracts sharing the external id" do
      let(:pending_contract) do
        create(:contract, :pending, organization:, customer:, catalog_plan: nil, external_id: "contract-1", code: "renewal")
      end

      before do
        pending_contract
        sso = create(:feature, organization:, code: "sso", name: "SSO", description: nil)
        create(:entitlement, :contract, organization:, contract: pending_contract, feature: sso)
      end

      it "returns a value_is_mandatory error on the contract code" do
        request

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "value_is_mandatory", field: "contract_code", meta: {}}])
      end

      context "with the code of one of them" do
        let(:params) { {contract_code: "renewal"} }
        let(:feature_code) { "sso" }

        it "reads that one" do
          request

          expect(response).to have_http_status(:success)
          expect(json).to eq(
            contract_entitlement: {lago_contract_id: pending_contract.id, feature_code: "sso", source: "contract", values: []}
          )
        end
      end

      context "with an unknown code" do
        let(:params) { {contract_code: "unknown"} }

        it "returns not found" do
          request

          expect(response).to be_v2_not_found_error("contract")
        end
      end

      [{contract_code: ""}, {contract_code: ["x"]}].each do |invalid_params|
        context "with the contract code #{invalid_params[:contract_code].inspect}" do
          let(:params) { invalid_params }

          it "returns a value_is_invalid error on the contract code" do
            request

            expect(response).to have_http_status(:unprocessable_content)
            expect(json).to eq(code: "validation_errors", details: [{code: "value_is_invalid", field: "contract_code", meta: {}}])
          end
        end
      end
    end

    context "with an unknown external id" do
      let(:external_id) { "unknown" }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("contract")
      end
    end

    context "with a contract of another organization" do
      let(:contract) { create(:contract, organization: other_organization, customer: create(:customer, organization: other_organization)) }
      let(:other_organization) { create(:organization) }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("contract")
      end
    end

    %w[page per_page limit after].each do |name|
      context "with the #{name} pagination parameter" do
        let(:params) { {name => "1"} }

        it "returns a not_paginated error" do
          request

          expect(response).to have_http_status(:bad_request)
          expect(json).to eq(code: "invalid_pagination_parameter", details: [{code: "not_paginated", field: name, meta: {}}])
        end
      end
    end

    context "with an expansion" do
      let(:params) { {expands: ["contract"]} }

      it "returns expand_not_supported" do
        request

        expect(response).to have_http_status(:bad_request)
        expect(json).to eq(
          code: "expand_not_supported",
          details: [{code: "not_expandable", field: "expands", meta: {invalid_values: ["contract"]}}]
        )
      end
    end

    context "without the product catalog", product_catalog: false do
      it "returns feature_unavailable" do
        request

        expect(response).to have_http_status(:forbidden)
        expect(json).to eq(code: "feature_unavailable", details: [])
      end
    end
  end

  describe "POST /api/v2/contracts/:external_id/entitlements" do
    subject(:request) { post_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements#{query}", request_params) }

    let(:external_id) { contract.external_id }
    let(:query) { "" }
    let(:beta_reports) { create(:feature, organization:, code: "beta_reports", name: "Beta reports", description: nil) }
    let(:limit) { create(:privilege, organization:, feature: beta_reports, code: "limit", name: nil, value_type: "integer") }
    let(:values) { [{privilege_code: "limit", value: 10}] }
    let(:request_params) { {entitlement: {feature_code: "beta_reports", values:}} }
    let(:granted_render) { beta_reports_render([{privilege_code: "limit", value: 10, plan_value: nil, source: "contract"}]) }

    # The beta_reports entitlement granted to the contract, in the v2 contract entitlement shape.
    def beta_reports_render(values, owner: contract)
      contract_entitlement_render(feature_code: "beta_reports", source: "contract", values:, owner:)
    end

    before do
      contract
      limit
    end

    shared_examples "a refused grant" do |status, body|
      it "refuses the grant and writes nothing" do
        expect { request }
          .to not_change(Entitlement::Entitlement.with_discarded, :count)
          .and not_change(Entitlement::EntitlementValue.with_discarded, :count)
          .and not_change(Entitlement::SubscriptionFeatureRemoval.with_discarded, :count)

        expect(response).to have_http_status(status)
        expect(json).to eq(body)
        expect(SendWebhookJob).not_to have_been_enqueued
      end
    end

    shared_examples "a grant not found" do |resource|
      it "returns not found and writes nothing" do
        expect { request }
          .to not_change(Entitlement::Entitlement.with_discarded, :count)
          .and not_change(Entitlement::EntitlementValue.with_discarded, :count)
          .and not_change(Entitlement::SubscriptionFeatureRemoval.with_discarded, :count)

        expect(response).to be_v2_not_found_error(resource)
      end
    end

    include_examples "requires API permission", "contract", "write"

    it "grants a feature the plan lacks with its values pinned, and a later read finds it" do
      request

      expect(response).to have_http_status(:success)
      expect(json).to eq(contract_entitlement: granted_render)
      expect(contract.entitlements.sole.values.map { [it.privilege.code, it.value] }).to eq([["limit", "10"]])

      get_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements/beta_reports")

      expect(response).to have_http_status(:success)
      expect(json).to eq(contract_entitlement: granted_render)
    end

    [nil, []].each do |blank_values|
      context "with values #{blank_values.inspect}" do
        let(:values) { blank_values }

        it "grants the feature with no values" do
          request

          expect(response).to have_http_status(:success)
          expect(json).to eq(contract_entitlement: beta_reports_render([]))
          expect(contract.entitlements.sole.values).to be_empty
        end
      end
    end

    context "without values" do
      let(:request_params) { {entitlement: {feature_code: "beta_reports"}} }

      it "grants the feature with no values" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(contract_entitlement: beta_reports_render([]))
      end
    end

    %i[pending draft].each do |status|
      context "with a #{status} contract" do
        let(:contract) { create(:contract, status, organization:, customer:, catalog_plan:, external_id: "contract-1") }

        it "grants the feature" do
          request

          expect(response).to have_http_status(:success)
          expect(json).to eq(contract_entitlement: granted_render)
          expect(contract.entitlements.sole.values.map(&:value)).to eq(["10"])
        end
      end
    end

    context "with a terminated contract" do
      let(:contract) { create(:contract, :terminated, organization:, customer:, catalog_plan:, external_id: "contract-1") }

      include_examples "a refused grant", :unprocessable_content,
        {code: "validation_errors", details: [{code: "contract_not_editable", field: "base", meta: {}}]}
    end

    context "with a plan feature removed from the contract after a pinned value" do
      let(:request_params) { {entitlement: {feature_code: "seats", values:}} }
      let(:values) { nil }

      before do
        put_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements/seats/values/max", {value: 60})
        delete_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements/seats")
      end

      it "drops the removal and gives the plan values back" do
        expect(contract.entitlement_removals.reload.map(&:entitlement_feature_id)).to eq([feature.id])

        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(contract_entitlement: seats(value: 50, source: "plan"))
        expect(contract.entitlement_removals.reload).to be_empty
        expect(Entitlement::Entitlement.where(contract_id: contract.id)).to be_empty
      end

      context "with a value equal to the plan value" do
        let(:values) { [{privilege_code: "max", value: 50}] }

        it "pins it as a contract value" do
          request

          expect(response).to have_http_status(:success)
          expect(json).to eq(contract_entitlement: seats(value: 50, source: "contract"))
        end
      end

      context "with a value" do
        let(:values) { [{privilege_code: "max", value: 70}] }

        it "grants the feature back with the value pinned" do
          request

          expect(response).to have_http_status(:success)
          expect(json).to eq(contract_entitlement: seats(value: 70, source: "contract"))
          expect(contract.entitlement_removals.reload).to be_empty
          expect(contract.entitlements.sole.values.map(&:value)).to eq(["70"])
        end
      end
    end

    context "with a plan feature that applies" do
      let(:request_params) { {entitlement: {feature_code: "seats"}} }

      include_examples "a refused grant", :unprocessable_content,
        {code: "validation_errors", details: [{code: "value_already_exist", field: "feature_code", meta: {}}]}
    end

    context "with a feature already granted" do
      before { post_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements", request_params) }

      include_examples "a refused grant", :unprocessable_content,
        {code: "validation_errors", details: [{code: "value_already_exist", field: "feature_code", meta: {}}]}

      it "keeps the first grant" do
        request

        get_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements/beta_reports")
        expect(json).to eq(contract_entitlement: granted_render)
      end
    end

    context "without the entitlement key" do
      let(:request_params) { {feature_code: "beta_reports", values:} }

      include_examples "a refused grant", :bad_request,
        {code: "missing_parameter", details: [{code: "missing", field: "entitlement", meta: {}}]}
    end

    context "when entitlement is not an object" do
      let(:request_params) { {entitlement: "beta_reports"} }

      include_examples "a refused grant", :bad_request,
        {code: "missing_parameter", details: [{code: "missing", field: "entitlement", meta: {}}]}
    end

    ["", nil].each do |feature_code|
      context "with a feature_code #{feature_code.inspect}" do
        let(:request_params) { {entitlement: {feature_code:, values:}} }

        include_examples "a refused grant", :unprocessable_content,
          {code: "validation_errors", details: [{code: "value_is_mandatory", field: "feature_code", meta: {}}]}
      end
    end

    context "without feature_code" do
      let(:request_params) { {entitlement: {values:}} }

      include_examples "a refused grant", :unprocessable_content,
        {code: "validation_errors", details: [{code: "value_is_mandatory", field: "feature_code", meta: {}}]}
    end

    [
      ["a list", ["beta_reports"]],
      ["an object", {code: "beta_reports"}]
    ].each do |name, feature_code|
      # permit drops a feature_code that is not a scalar.
      context "with a feature_code that is #{name}" do
        let(:request_params) { {entitlement: {feature_code:, values:}} }

        include_examples "a refused grant", :unprocessable_content,
          {code: "validation_errors", details: [{code: "value_is_mandatory", field: "feature_code", meta: {}}]}
      end
    end

    context "with an unknown feature" do
      let(:request_params) { {entitlement: {feature_code: "unknown", values: []}} }

      include_examples "a grant not found", "feature"
    end

    [
      ["values is a string", "limit"],
      ["values is an object", {privilege_code: "limit", value: 10}],
      ["an item is not an object", ["limit"]]
    ].each do |name, raw_values|
      context "when #{name}" do
        let(:values) { raw_values }

        include_examples "a refused grant", :unprocessable_content,
          {code: "validation_errors", details: [{code: "value_is_invalid", field: "values", meta: {}}]}
      end
    end

    context "with a numeric privilege_code" do
      let(:values) { [{privilege_code: 5, value: 10}] }

      before { create(:privilege, organization:, feature: beta_reports, code: "5", name: nil, value_type: "integer") }

      it "grants the privilege of the same string code" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(contract_entitlement: beta_reports_render([{privilege_code: "5", value: 10, plan_value: nil, source: "contract"}]))
      end
    end

    context "with a feature of another organization" do
      before do
        other_organization = create(:organization)
        create(:feature, organization: other_organization, code: "foreign", name: nil, description: nil)
      end

      let(:request_params) { {entitlement: {feature_code: "foreign"}} }

      include_examples "a grant not found", "feature"
    end

    context "with an unknown privilege" do
      let(:values) { [{privilege_code: "unknown", value: 10}] }

      include_examples "a grant not found", "privilege"
    end

    context "with an invalid integer value" do
      let(:values) { [{privilege_code: "tier", value: "gold"}, {privilege_code: "limit", value: "many"}] }

      before { create(:privilege, organization:, feature: beta_reports, code: "tier", name: nil, value_type: "string") }

      include_examples "a refused grant", :unprocessable_content,
        {code: "validation_errors", details: [{code: "value_is_invalid", field: "values[1].value", meta: {}}]}
    end

    context "with a select value outside its options" do
      let(:values) { [{privilege_code: "tier", value: "bronze"}] }

      before { create(:privilege, organization:, feature: beta_reports, code: "tier", name: nil, value_type: "select", config: {select_options: %w[gold silver]}) }

      include_examples "a refused grant", :unprocessable_content,
        {code: "validation_errors", details: [{code: "value_not_in_select_options", field: "values[0].value", meta: {allowed_values: %w[gold silver]}}]}
    end

    [
      ["without privilege_code", {value: 10}],
      ["with a null privilege_code", {privilege_code: nil, value: 10}],
      ["with a blank privilege_code", {privilege_code: "", value: 10}]
    ].each do |name, item|
      context "with an item #{name}" do
        let(:values) { [item] }

        include_examples "a refused grant", :unprocessable_content,
          {code: "validation_errors", details: [{code: "value_is_mandatory", field: "values[0].privilege_code", meta: {}}]}
      end
    end

    [
      ["without value", {privilege_code: "limit"}],
      ["with a null value", {privilege_code: "limit", value: nil}]
    ].each do |name, item|
      context "with an item #{name}" do
        let(:values) { [item] }

        include_examples "a refused grant", :unprocessable_content,
          {code: "validation_errors", details: [{code: "value_is_mandatory", field: "values[0].value", meta: {}}]}
      end
    end

    context "with a repeated privilege code" do
      let(:values) { [{privilege_code: "limit", value: 10}, {privilege_code: "limit", value: 20}] }

      include_examples "a refused grant", :unprocessable_content,
        {code: "validation_errors", details: [{code: "value_already_exist", field: "values[1].privilege_code", meta: {}}]}
    end

    # permit drops an attribute that is not a scalar, which then reads as missing.
    [
      ["a privilege_code is a list", [{privilege_code: ["limit"], value: 10}], "values[0].privilege_code"],
      ["a value is a list", [{privilege_code: "limit", value: [10]}], "values[0].value"],
      ["a value is an object", [{privilege_code: "limit", value: {max: 10}}], "values[0].value"]
    ].each do |name, raw_values, field|
      context "when #{name}" do
        let(:values) { raw_values }

        include_examples "a refused grant", :unprocessable_content,
          {code: "validation_errors", details: [{code: "value_is_mandatory", field:, meta: {}}]}
      end
    end

    context "with a form encoded body" do
      subject(:request) do
        post "/api/v2/contracts/#{external_id}/entitlements", params: request_params,
          headers: {"Accept" => "application/json", "Authorization" => "Bearer #{organization.api_keys.first.value}"}
      end

      it "grants the feature with its values" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(contract_entitlement: granted_render)
      end

      context "when values is not a list" do
        let(:values) { "limit" }

        include_examples "a refused grant", :unprocessable_content,
          {code: "validation_errors", details: [{code: "value_is_invalid", field: "values", meta: {}}]}
      end
    end

    context "with more values than an entitlement holds" do
      let(:values) { Array.new(51) { {privilege_code: "p_#{it}", value: "x"} } }

      before do
        now = Time.current
        rows = Array.new(51) do
          {organization_id: organization.id, entitlement_feature_id: beta_reports.id, code: "p_#{it}", value_type: "string", config: {}, created_at: now, updated_at: now}
        end
        Entitlement::Privilege.insert_all!(rows) # rubocop:disable Rails/SkipsModelValidations
      end

      include_examples "a refused grant", :unprocessable_content,
        {code: "validation_errors", details: [{code: "too_many_values", field: "values", meta: {max_items: 50}}]}
    end

    context "with more entitlements than a contract holds" do
      let(:values) { [] }

      before do
        # seats and 199 bulk features on the plan: 200 entitlements, the limit; the grant would make 201.
        now = Time.current
        rows = bulk_create_features(organization, 199).values.map do |feature_id|
          {organization_id: organization.id, catalog_plan_id: catalog_plan.id, entitlement_feature_id: feature_id, created_at: now, updated_at: now}
        end
        Entitlement::Entitlement.insert_all!(rows) # rubocop:disable Rails/SkipsModelValidations
      end

      include_examples "a refused grant", :unprocessable_content,
        {code: "validation_errors", details: [{code: "too_many_entitlements", field: "base", meta: {max_items: 200}}]}
    end

    context "with a pending and an active contract sharing the external id" do
      let(:pending_contract) do
        create(:contract, :pending, organization:, customer:, catalog_plan:, external_id: "contract-1", code: "renewal")
      end

      before { pending_contract }

      include_examples "a refused grant", :unprocessable_content,
        {code: "validation_errors", details: [{code: "value_is_mandatory", field: "contract_code", meta: {}}]}

      context "with the code of the pending one" do
        let(:query) { "?contract_code=renewal" }

        it "grants the feature on it" do
          request

          expect(response).to have_http_status(:success)
          expect(json).to eq(contract_entitlement: beta_reports_render([{privilege_code: "limit", value: 10, plan_value: nil, source: "contract"}], owner: pending_contract))
          expect(Entitlement::Entitlement.where(contract_id: contract.id)).to be_empty
        end
      end
    end

    context "with an unknown external id" do
      let(:external_id) { "unknown" }

      include_examples "a grant not found", "contract"
    end

    context "with a contract of another organization" do
      let(:external_id) do
        other_organization = create(:organization)
        create(:contract, organization: other_organization, customer: create(:customer, organization: other_organization), external_id: "foreign").external_id
      end

      include_examples "a grant not found", "contract"
    end

    context "with a pagination parameter" do
      let(:query) { "?limit=1" }

      include_examples "a refused grant", :bad_request,
        {code: "invalid_pagination_parameter", details: [{code: "not_paginated", field: "limit", meta: {}}]}
    end

    context "with an expansion" do
      let(:query) { "?expands[]=contract" }

      include_examples "a refused grant", :bad_request,
        {code: "expand_not_supported", details: [{code: "not_expandable", field: "expands", meta: {invalid_values: ["contract"]}}]}
    end

    it "sends no event without the entitlement_events feature flag" do
      request

      expect(response).to have_http_status(:success)
      expect(SendWebhookJob).not_to have_been_enqueued
      expect(Utils::ActivityLog).not_to have_received(:produce).with(anything, /\Acontract_entitlement\./, any_args)
    end

    context "with the entitlement_events feature flag" do
      before { organization.update!(feature_flags: organization.feature_flags | ["entitlement_events"]) }

      it "sends one contract_entitlement.created webhook and activity log" do
        expect { request }.to have_enqueued_job_after_commit(SendWebhookJob)
          .with("contract_entitlement.created", contract, {contract_entitlement: granted_render})

        expect(SendWebhookJob).to have_been_enqueued.once
        expect(Utils::ActivityLog).to have_received(:produce).with(
          contract, "contract_entitlement.created", after_commit: true,
          activity_object: granted_render,
          changes: {"values" => [nil, granted_render[:values]]}
        ).once
        expect(Utils::ActivityLog).to have_received(:produce).with(anything, /\Acontract_entitlement\./, any_args).once
      end
    end

    context "without the product catalog", product_catalog: false do
      include_examples "a refused grant", :forbidden, {code: "feature_unavailable", details: []}
    end
  end

  # The phase 1 merge is gone, and no other route takes a PATCH on the collection.
  describe "PATCH /api/v2/contracts/:external_id/entitlements" do
    subject(:request) { patch_with_token(organization, "/api/v2/contracts/#{contract.external_id}/entitlements", {entitlements: {seats: {max: 60}}}) }

    before { organization.update!(feature_flags: organization.feature_flags | ["entitlement_events"]) }

    it "answers 404 and changes no entitlement" do
      request

      expect(response).to be_not_found_error("resource")
      expect(Entitlement::Entitlement.where(contract:)).to be_empty
      expect(SendWebhookJob).not_to have_been_enqueued
    end
  end

  describe "DELETE /api/v2/contracts/:external_id/entitlements/:code" do
    subject(:request) { delete_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements/#{code}#{query}") }

    let(:external_id) { contract.external_id }
    let(:code) { "seats" }
    let(:query) { "" }
    let(:sso) { create(:privilege, organization:, feature:, code: "sso", name: "SSO", value_type: "boolean", created_at: 2.days.ago) }
    let(:contract_entitlement) { create(:entitlement, :contract, organization:, contract:, feature:) }
    let(:contract_value) { create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege:, value: 80) }
    let(:privilege_removal) { create(:subscription_feature_removal, :contract, organization:, contract:, privilege: sso) }
    # sso (2 days old, newer than max) is removed from the contract: it shows its plan value with a null value, and max
    # applies with the contract value.
    let(:seats_before_removal) do
      contract_entitlement_render(feature_code: "seats", source: "plan", values: [
        {privilege_code: "sso", value: nil, plan_value: true, source: "contract"},
        {privilege_code: "max", value: 80, plan_value: 50, source: "contract"}
      ])
    end
    let(:not_found_feature) do
      {code: "resource_not_found", details: [{code: "resource_not_found", field: "base", meta: {resource: "feature"}}]}
    end

    before do
      create(:entitlement_value, organization:, entitlement: plan_entitlement, privilege: sso, value: true)
      contract_value
      privilege_removal
    end

    shared_examples "a refused removal" do |status, body|
      it "refuses the removal" do
        request

        expect(response).to have_http_status(status)
        expect(json).to eq(body || not_found_feature)
        expect(contract.entitlement_removals.reload).to eq([privilege_removal])
        expect(contract_entitlement.reload).not_to be_discarded
        expect(SendWebhookJob).not_to have_been_enqueued
      end
    end

    include_examples "requires API permission", "contract", "write"

    it "removes the feature and returns it as it applied before the removal" do
      request

      expect(response).to have_http_status(:success)
      expect(json).to eq(contract_entitlement: seats_before_removal)
      expect(contract_entitlement.reload).to be_discarded
      expect(contract_value.reload).to be_discarded
      expect(privilege_removal.reload).to be_discarded
      expect(contract.entitlement_removals.reload.map(&:entitlement_feature_id)).to eq([feature.id])
      expect(plan_entitlement.reload).not_to be_discarded
      expect(Entitlement::SubscriptionEntitlement.for_contract(contract)).to be_empty
    end

    it "sends no event without the entitlement_events feature flag" do
      request

      expect(response).to have_http_status(:success)
      expect(SendWebhookJob).not_to have_been_enqueued
      expect(Utils::ActivityLog).not_to have_received(:produce).with(anything, /\Acontract_entitlement\./, any_args)
    end

    context "with the entitlement_events feature flag" do
      before { organization.update!(feature_flags: organization.feature_flags | ["entitlement_events"]) }

      it "sends one contract_entitlement.deleted webhook and activity log with the entitlement before the removal" do
        render = seats_before_removal

        expect { request }.to have_enqueued_job_after_commit(SendWebhookJob)
          .with("contract_entitlement.deleted", contract, {contract_entitlement: render})

        expect(SendWebhookJob).to have_been_enqueued.once
        expect(Utils::ActivityLog).to have_received(:produce).with(
          contract, "contract_entitlement.deleted", after_commit: true,
          activity_object: render,
          changes: {"values" => [render[:values], nil]}
        ).once
        expect(Utils::ActivityLog).to have_received(:produce).with(anything, /\Acontract_entitlement\./, any_args).once
      end
    end

    context "when a POST grants the feature again" do
      it "applies it again" do
        request
        post_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements", {entitlement: {feature_code: "seats", values: [{privilege_code: "max", value: 60}]}})

        expect(response).to have_http_status(:success)
        expect(json).to eq(
          contract_entitlement: contract_entitlement_render(
            feature_code: "seats",
            source: "plan",
            values: [
              {privilege_code: "sso", value: true, plan_value: true, source: "plan"},
              {privilege_code: "max", value: 60, plan_value: 50, source: "contract"}
            ]
          )
        )
        expect(contract.entitlement_removals.reload).to be_empty
      end
    end

    context "with a feature that only the contract grants" do
      let(:storage) { create(:feature, organization:, code: "storage") }
      let(:limit) { create(:privilege, organization:, feature: storage, code: "limit", value_type: "integer") }
      let(:storage_entitlement) { create(:entitlement, :contract, organization:, contract:, feature: storage) }
      let(:code) { "storage" }

      before { create(:entitlement_value, organization:, entitlement: storage_entitlement, privilege: limit, value: 10) }

      it "discards it and stores no removal" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(
          contract_entitlement: contract_entitlement_render(
            feature_code: "storage",
            source: "contract",
            values: [{privilege_code: "limit", value: 10, plan_value: nil, source: "contract"}]
          )
        )
        expect(storage_entitlement.reload).to be_discarded
        expect(contract.entitlement_removals.reload).to eq([privilege_removal])
        expect(Entitlement::SubscriptionEntitlement.for_contract(contract).map(&:code)).to eq(["seats"])
      end
    end

    context "with an encoded feature code containing /privileges/" do
      let(:code) { "storage%2Fprivileges%2Flimit" }
      let(:storage) { create(:feature, organization:, code: "storage/privileges/limit") }
      let(:limit) { create(:privilege, organization:, feature: storage, code: "limit", value_type: "integer") }
      let(:storage_entitlement) { create(:entitlement, :contract, organization:, contract:, feature: storage) }

      before { create(:entitlement_value, organization:, entitlement: storage_entitlement, privilege: limit, value: 10) }

      it "removes the feature" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(
          contract_entitlement: contract_entitlement_render(
            feature_code: "storage/privileges/limit",
            source: "contract",
            values: [{privilege_code: "limit", value: 10, plan_value: nil, source: "contract"}]
          )
        )
        expect(storage_entitlement.reload).to be_discarded
      end
    end

    # The value reset route matches a literal /values/, so an encoded code reaches the feature removal.
    context "with an encoded feature code containing /values/" do
      let(:code) { "storage%2Fvalues%2Flimit" }
      let(:storage) { create(:feature, organization:, code: "storage/values/limit") }
      let(:limit) { create(:privilege, organization:, feature: storage, code: "limit", value_type: "integer") }
      let(:storage_entitlement) { create(:entitlement, :contract, organization:, contract:, feature: storage) }

      before { create(:entitlement_value, organization:, entitlement: storage_entitlement, privilege: limit, value: 10) }

      it "removes the feature" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(
          contract_entitlement: contract_entitlement_render(
            feature_code: "storage/values/limit",
            source: "contract",
            values: [{privilege_code: "limit", value: 10, plan_value: nil, source: "contract"}]
          )
        )
        expect(storage_entitlement.reload).to be_discarded
      end
    end

    context "with an unknown feature" do
      let(:code) { "unknown" }

      include_examples "a refused removal", :not_found
    end

    # The phase 1 privilege removal is gone: the greedy feature code reads the whole path as an unknown feature.
    context "with a phase 1 privilege removal path" do
      let(:code) { "seats/privileges/sso" }

      include_examples "a refused removal", :not_found
    end

    context "with a feature that does not apply to the contract" do
      let(:code) { "storage" }

      before { create(:feature, organization:, code: "storage") }

      include_examples "a refused removal", :not_found
    end

    context "with a feature of another organization" do
      let(:code) { "storage" }

      before { create(:feature, organization: create(:organization), code: "storage") }

      include_examples "a refused removal", :not_found
    end

    context "with a feature already removed" do
      before { delete_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements/seats") }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("feature")
        expect(contract.entitlement_removals.reload.map(&:entitlement_feature_id)).to eq([feature.id])
      end
    end

    context "with a feature code containing a dot" do
      let(:code) { "storage.v2" }

      before { create(:entitlement, :contract, organization:, contract:, feature: create(:feature, organization:, code: "storage.v2")) }

      it "removes it" do
        request

        expect(response).to have_http_status(:success)
        expect(json[:contract_entitlement]).to include(feature_code: "storage.v2", source: "contract")
      end
    end

    context "with a pending and an active contract sharing the external id" do
      let(:pending_contract) { create(:contract, :pending, organization:, customer:, catalog_plan:, external_id: "contract-1", code: "renewal") }

      before { pending_contract }

      include_examples "a refused removal", :unprocessable_content,
        {code: "validation_errors", details: [{code: "value_is_mandatory", field: "contract_code", meta: {}}]}

      context "with the code of the pending one" do
        let(:query) { "?contract_code=renewal" }

        it "removes it from the pending one" do
          request

          # Nothing was removed from the pending contract: sso, the newer privilege, comes first.
          expect(response).to have_http_status(:success)
          expect(json).to eq(
            contract_entitlement: contract_entitlement_render(
              feature_code: "seats",
              source: "plan",
              owner: pending_contract,
              values: [
                {privilege_code: "sso", value: true, plan_value: true, source: "plan"},
                {privilege_code: "max", value: 50, plan_value: 50, source: "plan"}
              ]
            )
          )
          expect(pending_contract.entitlement_removals.map(&:entitlement_feature_id)).to eq([feature.id])
          expect(contract.entitlement_removals.reload).to eq([privilege_removal])
          expect(contract_entitlement.reload).not_to be_discarded
        end
      end

      context "with the code of the active one" do
        let(:query) { "?contract_code=#{contract.code}" }

        it "removes it from the active one" do
          request

          expect(response).to have_http_status(:success)
          expect(contract_entitlement.reload).to be_discarded
          expect(pending_contract.entitlement_removals).to be_empty
        end
      end
    end

    context "with a terminated contract" do
      let(:contract) { create(:contract, :terminated, organization:, customer:, catalog_plan:, external_id: "contract-1") }

      include_examples "a refused removal", :unprocessable_content,
        {code: "validation_errors", details: [{code: "contract_not_editable", field: "base", meta: {}}]}
    end

    context "with an unknown external id" do
      let(:external_id) { "unknown" }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("contract")
      end
    end

    context "with a contract of another organization" do
      let(:other_organization) { create(:organization) }
      let(:other_customer) { create(:customer, organization: other_organization) }
      let(:other_contract) { create(:contract, organization: other_organization, customer: other_customer) }
      let(:external_id) { other_contract.external_id }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("contract")
        expect(other_contract.entitlement_removals).to be_empty
      end
    end

    context "with a pagination parameter" do
      let(:query) { "?page=1" }

      include_examples "a refused removal", :bad_request,
        {code: "invalid_pagination_parameter", details: [{code: "not_paginated", field: "page", meta: {}}]}
    end

    context "with an expansion" do
      let(:query) { "?expands[]=contract" }

      include_examples "a refused removal", :bad_request,
        {code: "expand_not_supported", details: [{code: "not_expandable", field: "expands", meta: {invalid_values: ["contract"]}}]}
    end

    context "without the product catalog", product_catalog: false do
      include_examples "a refused removal", :forbidden, {code: "feature_unavailable", details: []}
    end
  end

  describe "PUT /api/v2/contracts/:external_id/entitlements/:code/values/:privilege_code" do
    subject(:request) do
      put_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements/#{feature_code}/values/#{privilege_code}#{query}", request_params)
    end

    let(:external_id) { contract.external_id }
    let(:feature_code) { "seats" }
    let(:privilege_code) { "max" }
    let(:query) { "" }
    let(:request_params) { {value: 50} }

    # The seats entitlement of the contract, in the v2 contract entitlement shape.
    def seats(values, owner: contract)
      {lago_contract_id: owner.id, feature_code: "seats", source: "plan", values:}
    end

    shared_examples "a refused value write" do |status, body|
      it "refuses the write" do
        request

        expect(response).to have_http_status(status)
        expect(json).to eq(body)
        expect(Entitlement::Entitlement.where(contract_id: contract.id)).to be_empty
        expect(contract.entitlement_removals.reload).to be_empty
        expect(SendWebhookJob).not_to have_been_enqueued
      end
    end

    include_examples "requires API permission", "contract", "write"

    it "keeps a value equal to the catalog plan value as a contract value" do
      request

      expect(response).to have_http_status(:success)
      expect(json).to eq(contract_entitlement: seats([{privilege_code: "max", value: 50, plan_value: 50, source: "contract"}]))
      expect(contract.entitlements.sole.values.map { [it.privilege.code, it.value] }).to eq([["max", "50"]])
    end

    it "still reads the pinned value after a catalog plan value change" do
      request
      plan_entitlement.values.find_by(privilege:).update!(value: "70")
      get_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements/seats")

      expect(json).to eq(contract_entitlement: seats([{privilege_code: "max", value: 50, plan_value: 70, source: "contract"}]))
    end

    it "sends no event without the entitlement_events feature flag" do
      request

      expect(response).to have_http_status(:success)
      expect(SendWebhookJob).not_to have_been_enqueued
      expect(Utils::ActivityLog).not_to have_received(:produce).with(anything, /\Acontract_entitlement\./, any_args)
    end

    context "with PATCH" do
      subject(:request) do
        patch_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements/seats/values/max", request_params)
      end

      it "keeps a value equal to the catalog plan value as a contract value" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(contract_entitlement: seats([{privilege_code: "max", value: 50, plan_value: 50, source: "contract"}]))
        expect(contract.entitlements.sole.values.map { [it.privilege.code, it.value] }).to eq([["max", "50"]])
      end
    end

    context "with a value different from the catalog plan value" do
      let(:request_params) { {value: 80} }

      it "stores it as a contract value" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(contract_entitlement: seats([{privilege_code: "max", value: 80, plan_value: 50, source: "contract"}]))
      end
    end

    context "with the entitlement_events feature flag" do
      before { organization.update!(feature_flags: organization.feature_flags | ["entitlement_events"]) }

      it "sends one contract_entitlement.updated webhook and activity log, as the source moves to the contract" do
        pinned = seats([{privilege_code: "max", value: 50, plan_value: 50, source: "contract"}])

        expect { request }.to have_enqueued_job_after_commit(SendWebhookJob)
          .with("contract_entitlement.updated", contract, {contract_entitlement: pinned})

        expect(SendWebhookJob).to have_been_enqueued.once
        expect(Utils::ActivityLog).to have_received(:produce).with(
          contract, "contract_entitlement.updated", after_commit: true,
          activity_object: pinned,
          changes: {"values" => [[{privilege_code: "max", value: 50, plan_value: 50, source: "plan"}], pinned[:values]]}
        ).once
        expect(Utils::ActivityLog).to have_received(:produce).with(anything, /\Acontract_entitlement\./, any_args).once
      end

      context "when the same value was already pinned" do
        before { put_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements/seats/values/max", request_params) }

        it "sends nothing" do
          expect { request }.not_to have_enqueued_job(SendWebhookJob)

          expect(response).to have_http_status(:success)
          expect(json).to eq(contract_entitlement: seats([{privilege_code: "max", value: 50, plan_value: 50, source: "contract"}]))
          expect(Utils::ActivityLog).to have_received(:produce).with(anything, /\Acontract_entitlement\./, any_args).once
        end
      end

      context "with a null value" do
        let(:request_params) { {value: nil} }

        it "sends one contract_entitlement.updated webhook and activity log with the entitlement after the removal" do
          expect { request }.to have_enqueued_job_after_commit(SendWebhookJob)
            .with("contract_entitlement.updated", contract, {contract_entitlement: seats([{privilege_code: "max", value: nil, plan_value: 50, source: "contract"}])})

          expect(SendWebhookJob).to have_been_enqueued.once
          expect(Utils::ActivityLog).to have_received(:produce).with(
            contract, "contract_entitlement.updated", after_commit: true,
            activity_object: seats([{privilege_code: "max", value: nil, plan_value: 50, source: "contract"}]),
            changes: {"values" => [[{privilege_code: "max", value: 50, plan_value: 50, source: "plan"}], [{privilege_code: "max", value: nil, plan_value: 50, source: "contract"}]]}
          ).once
          expect(Utils::ActivityLog).to have_received(:produce).with(anything, /\Acontract_entitlement\./, any_args).once
        end

        context "when the plan value was already removed" do
          before { put_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements/seats/values/max", request_params) }

          it "sends nothing" do
            expect { request }.not_to have_enqueued_job(SendWebhookJob)

            expect(response).to be_v2_not_found_error("privilege")
            expect(Utils::ActivityLog).to have_received(:produce).with(anything, /\Acontract_entitlement\./, any_args).once
          end
        end
      end
    end

    context "with a null value" do
      let(:request_params) { {value: nil} }

      it "removes the catalog plan value for the contract and returns the entitlement after the removal" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(contract_entitlement: seats([{privilege_code: "max", value: nil, plan_value: 50, source: "contract"}]))
        expect(contract.entitlement_removals.reload.map { [it.entitlement_privilege_id, it.entitlement_feature_id] })
          .to eq([[privilege.id, nil]])
        expect(plan_entitlement.values.reload.map(&:value)).to eq(["50"])
      end

      context "when the plan value was already removed" do
        before { put_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements/seats/values/max", request_params) }

        it "returns not found and adds no removal" do
          request

          expect(response).to be_v2_not_found_error("privilege")
          expect(contract.entitlement_removals.reload.map(&:entitlement_privilege_id)).to eq([privilege.id])
        end
      end

      context "with a privilege the catalog plan sets no value for" do
        let(:privilege_code) { "admins" }

        before { create(:privilege, organization:, feature:, code: "admins", name: nil, value_type: "integer") }

        include_examples "a refused value write", :unprocessable_content,
          {code: "validation_errors", details: [{code: "value_is_mandatory", field: "value", meta: {}}]}
      end

      context "with an unknown feature" do
        let(:feature_code) { "unknown" }

        include_examples "a refused value write", :not_found,
          {code: "resource_not_found", details: [{code: "resource_not_found", field: "base", meta: {resource: "feature"}}]}
      end

      context "with an unknown privilege" do
        let(:privilege_code) { "unknown" }

        include_examples "a refused value write", :not_found,
          {code: "resource_not_found", details: [{code: "resource_not_found", field: "base", meta: {resource: "privilege"}}]}
      end

      context "with a terminated contract" do
        let(:contract) { create(:contract, :terminated, organization:, customer:, catalog_plan:, external_id: "contract-1") }

        include_examples "a refused value write", :unprocessable_content,
          {code: "validation_errors", details: [{code: "contract_not_editable", field: "base", meta: {}}]}
      end
    end

    context "with a feature that only the contract grants, whose feature and privilege codes contain a dot" do
      let(:feature_code) { "storage.v2" }
      let(:privilege_code) { "limit.gb" }
      let(:request_params) { {value: 20} }

      before do
        storage = create(:feature, organization:, code: "storage.v2", name: "Storage", description: nil)
        limit = create(:privilege, organization:, feature: storage, code: "limit.gb", name: "Limit", value_type: "integer")
        contract_entitlement = create(:entitlement, :contract, organization:, contract:, feature: storage)
        create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege: limit, value: 10)
      end

      it "updates its value" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(
          contract_entitlement: {
            lago_contract_id: contract.id,
            feature_code: "storage.v2",
            source: "contract",
            values: [{privilege_code: "limit.gb", value: 20, plan_value: nil, source: "contract"}]
          }
        )
      end
    end

    context "with an encoded feature code containing /values/" do
      let(:feature_code) { "storage%2Fvalues%2Flimit" }
      let(:privilege_code) { "limit" }
      let(:request_params) { {value: 20} }

      before do
        storage = create(:feature, organization:, code: "storage/values/limit", name: "Storage", description: nil)
        limit = create(:privilege, organization:, feature: storage, code: "limit", name: "Limit", value_type: "integer")
        contract_entitlement = create(:entitlement, :contract, organization:, contract:, feature: storage)
        create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege: limit, value: 10)
      end

      it "updates its value" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(
          contract_entitlement: {
            lago_contract_id: contract.id,
            feature_code: "storage/values/limit",
            source: "contract",
            values: [{privilege_code: "limit", value: 20, plan_value: nil, source: "contract"}]
          }
        )
      end
    end

    context "with an unknown feature" do
      let(:feature_code) { "unknown" }

      include_examples "a refused value write", :not_found,
        {code: "resource_not_found", details: [{code: "resource_not_found", field: "base", meta: {resource: "feature"}}]}
    end

    context "with a feature of another organization" do
      let(:feature_code) { "storage" }
      let(:privilege_code) { "limit" }

      before do
        other_organization = create(:organization)
        storage = create(:feature, organization: other_organization, code: "storage")
        create(:privilege, organization: other_organization, feature: storage, code: "limit", value_type: "integer")
      end

      include_examples "a refused value write", :not_found,
        {code: "resource_not_found", details: [{code: "resource_not_found", field: "base", meta: {resource: "feature"}}]}
    end

    context "with a feature the contract is never granted" do
      let(:feature_code) { "storage" }
      let(:privilege_code) { "limit" }

      before { create(:privilege, organization:, feature: create(:feature, organization:, code: "storage"), code: "limit", value_type: "integer") }

      include_examples "a refused value write", :not_found,
        {code: "resource_not_found", details: [{code: "resource_not_found", field: "base", meta: {resource: "feature"}}]}
    end

    context "with a plan feature removed from the contract" do
      let(:removal) { create(:subscription_feature_removal, :contract, organization:, contract:, feature:) }

      before { removal }

      it "returns not found and keeps the removal" do
        request

        expect(response).to be_v2_not_found_error("feature")
        expect(contract.entitlement_removals.reload).to eq([removal])
        expect(Entitlement::Entitlement.where(contract_id: contract.id)).to be_empty
      end
    end

    context "with an unknown privilege" do
      let(:privilege_code) { "unknown" }

      include_examples "a refused value write", :not_found,
        {code: "resource_not_found", details: [{code: "resource_not_found", field: "base", meta: {resource: "privilege"}}]}
    end

    context "without a value" do
      let(:request_params) { {} }

      include_examples "a refused value write", :bad_request,
        {code: "missing_parameter", details: [{code: "missing", field: "value", meta: {}}]}
    end

    context "with a value of the wrong type" do
      let(:request_params) { {value: "many"} }

      include_examples "a refused value write", :unprocessable_content,
        {code: "validation_errors", details: [{code: "value_is_invalid", field: "value", meta: {}}]}
    end

    context "with an object value" do
      let(:request_params) { {value: {max: 60}} }

      include_examples "a refused value write", :unprocessable_content,
        {code: "validation_errors", details: [{code: "value_is_invalid", field: "value", meta: {}}]}
    end

    context "with a select value outside the options" do
      let(:privilege_code) { "invitation" }
      let(:request_params) { {value: "fax"} }

      before { create(:privilege, organization:, feature:, code: "invitation", name: nil, value_type: "select", config: {select_options: %w[email phone]}) }

      include_examples "a refused value write", :unprocessable_content,
        {
          code: "validation_errors",
          details: [{code: "value_not_in_select_options", field: "value", meta: {allowed_values: %w[email phone]}}]
        }
    end

    context "with a terminated contract" do
      let(:contract) { create(:contract, :terminated, organization:, customer:, catalog_plan:, external_id: "contract-1") }

      include_examples "a refused value write", :unprocessable_content,
        {code: "validation_errors", details: [{code: "contract_not_editable", field: "base", meta: {}}]}
    end

    context "with a draft contract" do
      let(:contract) { create(:contract, :draft, organization:, customer:, catalog_plan:, external_id: "contract-1") }

      it "writes the value" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(contract_entitlement: seats([{privilege_code: "max", value: 50, plan_value: 50, source: "contract"}]))
      end
    end

    context "with a pending and an active contract sharing the external id" do
      let(:pending_contract) do
        create(:contract, :pending, organization:, customer:, catalog_plan:, external_id: "contract-1", code: "renewal")
      end

      before { pending_contract }

      include_examples "a refused value write", :unprocessable_content,
        {code: "validation_errors", details: [{code: "value_is_mandatory", field: "contract_code", meta: {}}]}

      context "with the code of the pending one" do
        let(:query) { "?contract_code=renewal" }

        it "writes the value on it" do
          request

          expect(response).to have_http_status(:success)
          expect(json).to eq(
            contract_entitlement: seats([{privilege_code: "max", value: 50, plan_value: 50, source: "contract"}], owner: pending_contract)
          )
          expect(Entitlement::Entitlement.where(contract_id: contract.id)).to be_empty
          expect(pending_contract.entitlements.sole.values.map(&:value)).to eq(["50"])
        end
      end
    end

    context "with an unknown external id" do
      let(:external_id) { "unknown" }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("contract")
      end
    end

    context "with a contract of another organization" do
      let(:other_organization) { create(:organization) }
      let(:contract) { create(:contract, organization: other_organization, customer: create(:customer, organization: other_organization)) }

      it "returns not found and writes nothing" do
        request

        expect(response).to be_v2_not_found_error("contract")
        expect(contract.entitlements).to be_empty
      end
    end

    context "without the product catalog", product_catalog: false do
      include_examples "a refused value write", :forbidden, {code: "feature_unavailable", details: []}
    end
  end

  describe "DELETE /api/v2/contracts/:external_id/entitlements/:code/values/:privilege_code" do
    subject(:request) do
      delete_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements/#{feature_code}/values/#{privilege_code}#{query}")
    end

    let(:external_id) { contract.external_id }
    let(:feature_code) { "seats" }
    let(:privilege_code) { "max" }
    let(:query) { "" }
    let(:contract_entitlement) { create(:entitlement, :contract, organization:, contract:, feature:) }
    let(:contract_value) { create(:entitlement_value, organization:, entitlement: contract_entitlement, privilege:, value: 80) }
    let(:plan_value) { {privilege_code: "max", value: 50, plan_value: 50, source: "plan"} }
    let(:pinned_value) { {privilege_code: "max", value: 80, plan_value: 50, source: "contract"} }

    before { contract_value }

    # The seats entitlement of the contract, in the v2 contract entitlement shape.
    def seats(values, owner: contract)
      {lago_contract_id: owner.id, feature_code: "seats", source: "plan", values:}
    end

    shared_examples "a refused value reset" do |status, body|
      it "refuses the reset" do
        request

        expect(response).to have_http_status(status)
        expect(json).to eq(body)
        expect(contract_value.reload).not_to be_discarded
        expect(SendWebhookJob).not_to have_been_enqueued
        expect(Utils::ActivityLog).not_to have_received(:produce).with(anything, /\Acontract_entitlement\./, any_args)
      end
    end

    include_examples "requires API permission", "contract", "write"

    it "drops the contract value and returns the catalog plan value" do
      request

      expect(response).to have_http_status(:success)
      expect(json).to eq(contract_entitlement: seats([plan_value]))
      expect(contract_value.reload).to be_discarded
      expect(plan_entitlement.values.reload.map(&:value)).to eq(["50"])
    end

    it "sends no event without the entitlement_events feature flag" do
      request

      expect(response).to have_http_status(:success)
      expect(SendWebhookJob).not_to have_been_enqueued
      expect(Utils::ActivityLog).not_to have_received(:produce).with(anything, /\Acontract_entitlement\./, any_args)
    end

    context "when the value was already reset" do
      before { delete_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements/seats/values/max") }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("entitlement_value")
        expect(json).to eq(
          code: "resource_not_found",
          details: [{code: "resource_not_found", field: "base", meta: {resource: "entitlement_value"}}]
        )
        expect(contract_value.reload).to be_discarded
      end
    end

    context "with a catalog plan value the contract never overrode" do
      let(:contract_value) { nil }

      it "returns not found and writes nothing" do
        request

        expect(response).to be_v2_not_found_error("entitlement_value")
        expect(Entitlement::Entitlement.where(contract_id: contract.id)).to be_empty
        expect(contract.entitlement_removals.reload).to be_empty
      end
    end

    context "with a catalog plan value removed for the contract" do
      let(:contract_value) { nil }
      let(:removal) { create(:subscription_feature_removal, :contract, organization:, contract:, privilege:) }
      let(:other_contract) { create(:contract, organization:, customer:, catalog_plan:, external_id: "contract-2") }
      let(:other_removal) { create(:subscription_feature_removal, :contract, organization:, contract: other_contract, privilege:) }

      before do
        removal
        other_removal
      end

      it "brings the catalog plan value back for this contract only" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(contract_entitlement: seats([plan_value]))
        expect(removal.reload).to be_discarded
        expect(other_removal.reload).not_to be_discarded
      end
    end

    context "with the entitlement_events feature flag" do
      before { organization.update!(feature_flags: organization.feature_flags | ["entitlement_events"]) }

      it "sends one contract_entitlement.updated webhook and activity log with the entitlement after the reset" do
        expect { request }.to have_enqueued_job_after_commit(SendWebhookJob)
          .with("contract_entitlement.updated", contract, {contract_entitlement: seats([plan_value])})

        expect(SendWebhookJob).to have_been_enqueued.once
        expect(Utils::ActivityLog).to have_received(:produce).with(
          contract, "contract_entitlement.updated", after_commit: true,
          activity_object: seats([plan_value]),
          changes: {"values" => [[pinned_value], [plan_value]]}
        ).once
        expect(Utils::ActivityLog).to have_received(:produce).with(anything, /\Acontract_entitlement\./, any_args).once
      end

      context "when the value was already reset" do
        before { delete_with_token(organization, "/api/v2/contracts/#{external_id}/entitlements/seats/values/max") }

        it "sends nothing more" do
          expect { request }.not_to have_enqueued_job(SendWebhookJob)

          expect(response).to be_v2_not_found_error("entitlement_value")
          expect(Utils::ActivityLog).to have_received(:produce).with(anything, /\Acontract_entitlement\./, any_args).once
        end
      end

      context "with a terminated contract" do
        let(:contract) { create(:contract, :terminated, organization:, customer:, catalog_plan:, external_id: "contract-1") }

        include_examples "a refused value reset", :unprocessable_content,
          {code: "validation_errors", details: [{code: "contract_not_editable", field: "base", meta: {}}]}
      end
    end

    context "with a feature that only the contract grants, whose feature and privilege codes contain a dot" do
      let(:feature_code) { "storage.v2" }
      let(:privilege_code) { "limit.gb" }
      let(:storage) { create(:feature, organization:, code: "storage.v2", name: "Storage", description: nil) }
      let(:limit) { create(:privilege, organization:, feature: storage, code: "limit.gb", name: "Limit", value_type: "integer") }
      let(:storage_entitlement) { create(:entitlement, :contract, organization:, contract:, feature: storage) }
      let(:contract_value) { create(:entitlement_value, organization:, entitlement: storage_entitlement, privilege: limit, value: 10) }

      it "drops the value and keeps the feature granted" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(contract_entitlement: {lago_contract_id: contract.id, feature_code: "storage.v2", source: "contract", values: []})
        expect(contract_value.reload).to be_discarded
        expect(storage_entitlement.reload).not_to be_discarded
      end
    end

    # The feature removal is drawn after this route and matches the encoded code whole, so the reset must reach it.
    context "with an encoded feature code containing /values/" do
      let(:feature_code) { "storage%2Fvalues%2Flimit" }
      let(:privilege_code) { "limit" }
      let(:storage) { create(:feature, organization:, code: "storage/values/limit", name: "Storage", description: nil) }
      let(:limit) { create(:privilege, organization:, feature: storage, code: "limit", name: "Limit", value_type: "integer") }
      let(:storage_entitlement) { create(:entitlement, :contract, organization:, contract:, feature: storage) }
      let(:contract_value) { create(:entitlement_value, organization:, entitlement: storage_entitlement, privilege: limit, value: 10) }

      it "drops the value and keeps the feature granted" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(
          contract_entitlement: {lago_contract_id: contract.id, feature_code: "storage/values/limit", source: "contract", values: []}
        )
        expect(contract_value.reload).to be_discarded
        expect(storage_entitlement.reload).not_to be_discarded
      end
    end

    context "with an unknown feature" do
      let(:feature_code) { "unknown" }

      include_examples "a refused value reset", :not_found,
        {code: "resource_not_found", details: [{code: "resource_not_found", field: "base", meta: {resource: "feature"}}]}
    end

    context "with a feature of another organization" do
      let(:feature_code) { "storage" }
      let(:privilege_code) { "limit" }

      before do
        other_organization = create(:organization)
        storage = create(:feature, organization: other_organization, code: "storage")
        create(:privilege, organization: other_organization, feature: storage, code: "limit", value_type: "integer")
      end

      include_examples "a refused value reset", :not_found,
        {code: "resource_not_found", details: [{code: "resource_not_found", field: "base", meta: {resource: "feature"}}]}
    end

    context "with a feature the contract is never granted" do
      let(:feature_code) { "storage" }
      let(:privilege_code) { "limit" }

      before { create(:privilege, organization:, feature: create(:feature, organization:, code: "storage"), code: "limit", value_type: "integer") }

      include_examples "a refused value reset", :not_found,
        {code: "resource_not_found", details: [{code: "resource_not_found", field: "base", meta: {resource: "feature"}}]}
    end

    context "with a plan feature removed from the contract" do
      let(:contract_value) { nil }
      let(:removal) { create(:subscription_feature_removal, :contract, organization:, contract:, feature:) }

      before { removal }

      it "returns not found and keeps the removal" do
        request

        expect(response).to be_v2_not_found_error("feature")
        expect(contract.entitlement_removals.reload).to eq([removal])
      end
    end

    context "with an unknown privilege" do
      let(:privilege_code) { "unknown" }

      include_examples "a refused value reset", :not_found,
        {code: "resource_not_found", details: [{code: "resource_not_found", field: "base", meta: {resource: "privilege"}}]}
    end

    context "with a terminated contract" do
      let(:contract) { create(:contract, :terminated, organization:, customer:, catalog_plan:, external_id: "contract-1") }

      include_examples "a refused value reset", :unprocessable_content,
        {code: "validation_errors", details: [{code: "contract_not_editable", field: "base", meta: {}}]}

      context "with an unknown feature" do
        let(:feature_code) { "unknown" }

        include_examples "a refused value reset", :unprocessable_content,
          {code: "validation_errors", details: [{code: "contract_not_editable", field: "base", meta: {}}]}
      end
    end

    context "with a canceled contract" do
      let(:contract) { create(:contract, :canceled, organization:, customer:, catalog_plan:, external_id: "contract-1") }

      include_examples "a refused value reset", :unprocessable_content,
        {code: "validation_errors", details: [{code: "contract_not_editable", field: "base", meta: {}}]}
    end

    context "with a draft contract" do
      let(:contract) { create(:contract, :draft, organization:, customer:, catalog_plan:, external_id: "contract-1") }

      it "drops the contract value" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(contract_entitlement: seats([plan_value]))
        expect(contract_value.reload).to be_discarded
      end
    end

    context "with a pending and an active contract sharing the external id" do
      let(:pending_contract) do
        create(:contract, :pending, organization:, customer:, catalog_plan:, external_id: "contract-1", code: "renewal")
      end
      let(:pending_entitlement) { create(:entitlement, :contract, organization:, contract: pending_contract, feature:) }
      let(:pending_value) { create(:entitlement_value, organization:, entitlement: pending_entitlement, privilege:, value: 90) }

      before { pending_value }

      include_examples "a refused value reset", :unprocessable_content,
        {code: "validation_errors", details: [{code: "value_is_mandatory", field: "contract_code", meta: {}}]}

      context "with the code of the pending one" do
        let(:query) { "?contract_code=renewal" }

        it "drops the value of the pending one only" do
          request

          expect(response).to have_http_status(:success)
          expect(json).to eq(contract_entitlement: seats([plan_value], owner: pending_contract))
          expect(pending_value.reload).to be_discarded
          expect(contract_value.reload).not_to be_discarded
        end
      end
    end

    context "with an unknown external id" do
      let(:external_id) { "unknown" }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("contract")
        expect(contract_value.reload).not_to be_discarded
      end
    end

    context "with a contract of another organization" do
      let(:other_organization) { create(:organization) }
      let(:contract) { create(:contract, organization: other_organization, customer: create(:customer, organization: other_organization)) }
      let(:contract_value) { nil }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("contract")
      end
    end

    context "without the product catalog", product_catalog: false do
      include_examples "a refused value reset", :forbidden, {code: "feature_unavailable", details: []}
    end
  end
end
