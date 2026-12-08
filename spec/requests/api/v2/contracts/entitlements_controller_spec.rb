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
        entitlement: {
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
          entitlement: {
            lago_contract_id: contract.id,
            feature_code: "seats",
            source: "plan",
            values: [{privilege_code: "max", value: 80, plan_value: 50, source: "contract"}]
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
          entitlement: {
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
          entitlement: {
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
            entitlement: {lago_contract_id: pending_contract.id, feature_code: "sso", source: "contract", values: []}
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

    context "without the product catalog", product_catalog: false do
      it "returns feature_unavailable" do
        request

        expect(response).to have_http_status(:forbidden)
        expect(json).to eq(code: "feature_unavailable", details: [])
      end
    end
  end
end
