# frozen_string_literal: true

require "rails_helper"

RSpec.describe Api::V2::Plans::EntitlementsController do
  let_it_be(:organization, refind: true) { create_default(:organization) }
  let(:catalog_plan) { create(:catalog_plan, organization:, code: "premium") }
  let(:feature) { create(:feature, organization:, code: "seats", name: "Seats", description: nil) }
  let(:privilege) { create(:privilege, organization:, feature:, code: "max", name: nil, value_type: "integer") }
  let(:entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature:) }

  shared_examples "an update of one value" do |http_method|
    subject(:request) do
      public_send(:"#{http_method}_with_token", organization, "/api/v2/plans/#{plan_code}/entitlements/#{feature_code}/values/#{privilege_code}#{query}", request_params)
    end

    let(:plan_code) { catalog_plan.code }
    let(:feature_code) { feature.code }
    let(:privilege_code) { privilege.code }
    let(:query) { "" }
    let(:request_params) { {value: 60} }

    before do
      privilege
      entitlement
      allow(Utils::ActivityLog).to receive(:produce).and_call_original
    end

    include_examples "requires API permission", "plan", "write"

    it "creates the value and renders the entitlement" do
      expect { request }.to change(Entitlement::EntitlementValue, :count).by(1)

      expect(response).to have_http_status(:success)
      expect(json).to eq(plan_entitlement: entitlement_json(entitlement, [{privilege_code: "max", value: 60}]))
      expect(entitlement.values.sole).to have_attributes(privilege:, value: "60")
    end

    context "with a string value" do
      let(:request_params) { {value: "60"} }

      it "casts it" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(plan_entitlement: entitlement_json(entitlement, [{privilege_code: "max", value: 60}]))
      end
    end

    context "with a value already set" do
      let(:request_params) { {value: 70} }
      let(:value) { create(:entitlement_value, organization:, entitlement:, privilege:, value: "60") }

      before { value }

      it "updates it" do
        expect { request }.not_to change(Entitlement::EntitlementValue, :count)

        expect(response).to have_http_status(:success)
        expect(json).to eq(plan_entitlement: entitlement_json(entitlement, [{privilege_code: "max", value: 70}]))
        expect(value.reload.value).to eq("70")
      end
    end

    context "with the entitlement_events flag" do
      before do
        organization.enable_feature_flag!(:entitlement_events)
        allow(Utils::ActivityLog).to receive(:available?).and_return(true)
      end

      it "sends one plan_entitlement.updated webhook and activity log and touches the entitlement" do
        travel_to(1.hour.from_now) do
          expect { request }.to have_enqueued_job_after_commit(SendWebhookJob)
            .with("plan_entitlement.updated", entitlement).exactly(:once)
        end

        expect(response).to have_http_status(:success)
        expect(Utils::ActivityLog).to have_received(:produce).with(
          entitlement, "plan_entitlement.updated", after_commit: true,
          changes: {"values" => [[], [{privilege_code: "max", value: 60}]]},
          activity_object: hash_including(lago_id: entitlement.id, values: [{privilege_code: "max", value: 60}])
        ).once
        expect(Utils::ActivityLog).to have_received(:produce).once
        expect(entitlement.reload.updated_at).to be > entitlement.created_at
      end

      context "with the same value already stored" do
        let(:request_params) { {value: "60"} }

        before { create(:entitlement_value, organization:, entitlement:, privilege:, value: "60") }

        it "answers the entitlement and sends nothing, writes nothing" do
          expect { request }
            .to not_have_enqueued_job(SendWebhookJob)
            .and not_change { entitlement.reload.updated_at }

          expect(response).to have_http_status(:success)
          expect(json).to eq(plan_entitlement: entitlement_json(entitlement, [{privilege_code: "max", value: 60}]))
          expect(Utils::ActivityLog).not_to have_received(:produce)
        end
      end
    end

    it "sends nothing without the entitlement_events flag" do
      expect { request }.not_to have_enqueued_job(SendWebhookJob)

      expect(response).to have_http_status(:success)
      expect(Utils::ActivityLog).not_to have_received(:produce)
    end

    context "with codes containing a dot and a slash" do
      let(:catalog_plan) { create(:catalog_plan, organization:, code: "a.b") }
      let(:feature) { create(:feature, organization:, code: "seats/v2", name: "Seats", description: nil) }
      let(:privilege) { create(:privilege, organization:, feature:, code: "max.users", name: nil, value_type: "integer") }

      it "sets the value" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(plan_entitlement: entitlement_json(entitlement, [{privilege_code: "max.users", value: 60}]))
      end
    end

    context "with an unknown plan code" do
      let(:plan_code) { "unknown" }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("plan")
      end
    end

    context "with the catalog plan of another organization" do
      let(:plan_code) { create(:catalog_plan, organization: create(:organization), code: "shared").code }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("plan")
      end
    end

    context "with a legacy plan code" do
      let(:plan_code) { create(:plan, organization:, code: "legacy").code }

      before { allow(Entitlement::PlanEntitlementValueUpdateService).to receive(:call).and_call_original }

      it "returns not found without calling the service" do
        request

        expect(response).to be_v2_not_found_error("plan")
        expect(Entitlement::PlanEntitlementValueUpdateService).not_to have_received(:call)
      end
    end

    context "with a feature the plan does not grant" do
      let(:entitlement) { nil }

      it "returns not found and creates no entitlement" do
        expect { request }
          .to not_change(Entitlement::Entitlement.with_discarded, :count)
          .and not_change(Entitlement::EntitlementValue.with_discarded, :count)

        expect(response).to be_v2_not_found_error("feature")
      end
    end

    context "with a discarded feature" do
      before { feature.discard! }

      it "returns not found and writes nothing" do
        expect { request }.not_to change(Entitlement::EntitlementValue.with_discarded, :count)

        expect(response).to be_v2_not_found_error("feature")
      end
    end

    context "with a privilege the feature lacks" do
      let(:privilege_code) { "unknown" }

      it "returns not found and writes nothing" do
        expect { request }.not_to change(Entitlement::EntitlementValue.with_discarded, :count)

        expect(response).to be_v2_not_found_error("privilege")
      end
    end

    context "with a null value" do
      let(:request_params) { {value: nil} }

      it "returns value_is_mandatory" do
        expect { request }.not_to change(Entitlement::EntitlementValue.with_discarded, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "value_is_mandatory", field: "value", meta: {}}])
      end
    end

    context "with a value of the wrong type" do
      let(:request_params) { {value: "abc"} }

      it "returns value_is_invalid" do
        expect { request }.not_to change(Entitlement::EntitlementValue.with_discarded, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "value_is_invalid", field: "value", meta: {}}])
      end
    end

    context "with a select value outside its options" do
      let(:privilege) do
        create(:privilege, organization:, feature:, code: "invitation", name: nil, value_type: "select", config: {select_options: %w[email phone]})
      end
      let(:request_params) { {value: "fax"} }

      it "returns value_not_in_select_options with the allowed values" do
        expect { request }.not_to change(Entitlement::EntitlementValue.with_discarded, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(
          code: "validation_errors",
          details: [{code: "value_not_in_select_options", field: "value", meta: {allowed_values: %w[email phone]}}]
        )
      end
    end

    context "with 50 values on the entitlement" do
      before do
        50.times do |index|
          other = create(:privilege, organization:, feature:, code: "p#{index}", value_type: "string")
          create(:entitlement_value, organization:, entitlement:, privilege: other, value: "x")
        end
      end

      it "returns too_many_values and writes nothing" do
        expect { request }.not_to change(Entitlement::EntitlementValue.with_discarded, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "too_many_values", field: "base", meta: {max_items: 50}}])
      end

      context "with a null value" do
        let(:request_params) { {value: nil} }

        it "returns value_is_mandatory rather than too_many_values" do
          expect { request }.not_to change(Entitlement::EntitlementValue.with_discarded, :count)

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(code: "validation_errors", details: [{code: "value_is_mandatory", field: "value", meta: {}}])
        end
      end
    end

    context "without the value key" do
      let(:request_params) { {} }

      it "returns a missing parameter error" do
        expect { request }.not_to change(Entitlement::EntitlementValue.with_discarded, :count)

        expect(response).to have_http_status(:bad_request)
        expect(json).to eq(code: "missing_parameter", details: [{code: "missing", field: "value", meta: {}}])
      end
    end

    context "with expands" do
      let(:query) { "?expands[]=feature" }

      it "returns expand_not_supported" do
        request

        expect(response).to have_http_status(:bad_request)
        expect(json).to eq(
          code: "expand_not_supported",
          details: [{code: "not_expandable", field: "expands", meta: {invalid_values: ["feature"]}}]
        )
      end
    end

    context "with a pagination parameter" do
      let(:query) { "?limit=1" }

      it "returns a not_paginated error and writes nothing" do
        expect { request }.not_to change(Entitlement::EntitlementValue.with_discarded, :count)

        expect(response).to have_http_status(:bad_request)
        expect(json).to eq(code: "invalid_pagination_parameter", details: [{code: "not_paginated", field: "limit", meta: {}}])
      end
    end

    context "without the product catalog", product_catalog: false do
      it "returns feature_unavailable" do
        request

        expect(response).to have_http_status(:forbidden)
        expect(json).to eq(code: "feature_unavailable", details: [])
      end
    end

    context "without an API key" do
      it "returns unauthorized" do
        public_send(http_method, "/api/v2/plans/#{plan_code}/entitlements/#{feature_code}/values/#{privilege_code}", params: request_params.to_json)

        expect(response).to have_http_status(:unauthorized)
      end
    end
  end

  describe "PUT /api/v2/plans/:plan_code/entitlements/:feature_code/values/:privilege_code" do
    include_examples "an update of one value", :put
  end

  describe "PATCH /api/v2/plans/:plan_code/entitlements/:feature_code/values/:privilege_code" do
    include_examples "an update of one value", :patch
  end

  def entitlement_json(entitlement, values)
    entitlement = Entitlement::Entitlement.with_discarded.find(entitlement.id)

    {
      lago_id: entitlement.id,
      plan_code: entitlement.catalog_plan.code,
      feature_code: entitlement.feature.code,
      values:,
      created_at: entitlement.created_at.iso8601(6),
      updated_at: entitlement.updated_at.iso8601(6),
      deleted_at: nil
    }
  end
end
