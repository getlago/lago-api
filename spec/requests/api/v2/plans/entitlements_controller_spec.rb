# frozen_string_literal: true

require "rails_helper"

# The entitlements render in the v1 shape: no datetime to render to the microsecond.
RSpec.describe Api::V2::Plans::EntitlementsController do
  let_it_be(:organization, refind: true) { create_default(:organization) }
  let(:catalog_plan) { create(:catalog_plan, organization:, code: "premium") }
  let(:feature) { create(:feature, organization:, code: "seats", name: "Seats", description: nil) }
  let(:privilege) { create(:privilege, organization:, feature:, code: "max", name: nil, value_type: "integer") }
  let(:entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature:) }

  describe "GET /api/v2/plans/:plan_code/entitlements" do
    subject(:request) { get_with_token(organization, "/api/v2/plans/#{plan_code}/entitlements#{query}") }

    let(:plan_code) { catalog_plan.code }
    let(:query) { "" }
    let(:entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature:) }
    let(:sso) { create(:feature, organization:, code: "sso", name: "SSO", description: "Single sign-on") }
    let(:sso_privilege) { create(:privilege, organization:, feature: sso, code: "enabled", name: "Enabled", value_type: "boolean") }
    let(:sso_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: sso, created_at: 1.day.ago) }
    let(:seats_body) { plan_entitlement_json(entitlement, [{privilege_code: "max", value: 50}]) }
    let(:sso_body) { plan_entitlement_json(sso_entitlement, [{privilege_code: "enabled", value: true}]) }

    before do
      create(:entitlement_value, organization:, entitlement:, privilege:, value: "50")
      create(:entitlement_value, organization:, entitlement: sso_entitlement, privilege: sso_privilege, value: "true")
    end

    include_examples "requires API permission", "plan", "read"

    it "lists every entitlement of the catalog plan, newest first, without pagination", :bullet do
      request

      expect(response).to have_http_status(:success)
      expect(json).to eq(plan_entitlements: [seats_body, sso_body])
    end

    context "with two values on an entitlement" do
      let(:admins) do
        create(:privilege, organization:, feature:, code: "admins", name: "Admins", value_type: "integer", created_at: 1.day.ago)
      end

      before do
        # Its value is written after the max one, but its privilege is older: the order comes from the privileges.
        create(:entitlement_value, organization:, entitlement:, privilege: admins, value: "5")
      end

      it "lists its privileges newest privilege first" do
        request

        expect(response).to have_http_status(:success)
        expect(json[:plan_entitlements].first[:values].pluck(:privilege_code)).to eq(%w[max admins])
      end
    end

    context "with two entitlements created at the same time" do
      let(:sso_entitlement) do
        create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: sso, created_at: entitlement.created_at)
      end

      it "orders them by id" do
        request

        expect(response).to have_http_status(:success)
        expect(json[:plan_entitlements]).to eq([[entitlement.id, seats_body], [sso_entitlement.id, sso_body]].sort_by(&:first).map(&:last))
      end
    end

    context "with a discarded entitlement" do
      before { sso_entitlement.discard! }

      it "does not list it" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(plan_entitlements: [seats_body])
      end
    end

    context "with an entitlement of a discarded feature" do
      before { sso.discard! }

      it "does not list it" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(plan_entitlements: [seats_body])
        expect(sso_entitlement.reload).not_to be_discarded
      end
    end

    context "with a discarded privilege and a discarded value" do
      let(:min_privilege) { create(:privilege, organization:, feature:, code: "min", value_type: "integer") }
      let(:burst_privilege) { create(:privilege, organization:, feature:, code: "burst", value_type: "integer") }

      before do
        create(:entitlement_value, organization:, entitlement:, privilege: min_privilege, value: "10")
        create(:entitlement_value, organization:, entitlement:, privilege: burst_privilege, value: "5").discard!
        min_privilege.discard!
      end

      it "lists only the kept values of kept privileges", :bullet do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(plan_entitlements: [seats_body, sso_body])
      end
    end

    context "with an entitlement of another catalog plan" do
      let(:sso_entitlement) do
        create(:entitlement, :catalog_plan, organization:, catalog_plan: create(:catalog_plan, organization:, code: "other"), feature: sso)
      end

      it "does not list it" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(plan_entitlements: [seats_body])
      end
    end

    context "without entitlements" do
      let(:plan_code) { create(:catalog_plan, organization:, code: "empty").code }

      it "returns an empty list" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(plan_entitlements: [])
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

    [
      ["limit", "1"],
      ["page", "1"],
      ["per_page", "1"],
      ["after", "x"],
      ["before", "x"],
      ["include_total_count", "true"]
    ].each do |name, value|
      context "with the #{name} pagination parameter" do
        let(:query) { "?#{name}=#{value}" }

        it "returns a not_paginated error" do
          request

          expect(response).to have_http_status(:bad_request)
          expect(json).to eq(code: "invalid_pagination_parameter", details: [{code: "not_paginated", field: name, meta: {}}])
        end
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
      let(:legacy_plan) { create(:plan, organization:, code: "legacy") }
      let(:plan_code) { legacy_plan.code }

      before do
        legacy_entitlement = create(:entitlement, organization:, plan: legacy_plan, feature:)
        create(:entitlement_value, organization:, entitlement: legacy_entitlement, privilege:, value: "30")
      end

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("plan")
      end
    end

    context "with a deleted catalog plan" do
      let(:catalog_plan) { create(:catalog_plan, organization:, code: "premium", deleted_at: Time.current) }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("plan")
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

  describe "GET /api/v2/plans/:plan_code/entitlements/:code" do
    subject(:request) { get_with_token(organization, "/api/v2/plans/#{plan_code}/entitlements/#{feature_code}#{query}") }

    let(:plan_code) { catalog_plan.code }
    let(:feature_code) { feature.code }
    let(:query) { "" }
    let(:entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature:) }
    let(:sso) { create(:feature, organization:, code: "sso", name: "SSO", description: "Single sign-on") }

    before do
      create(:entitlement_value, organization:, entitlement:, privilege:, value: "50")
      create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: sso)
    end

    include_examples "requires API permission", "plan", "read"

    it "returns the entitlement of the catalog plan", :bullet do
      request

      expect(response).to have_http_status(:success)
      expect(json).to eq(plan_entitlement: plan_entitlement_json(entitlement, [{privilege_code: "max", value: 50}]))
    end

    context "with a feature code containing a dot" do
      let(:feature) { create(:feature, organization:, code: "seats.v2", name: "Seats", description: nil) }

      it "returns the entitlement" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(plan_entitlement: plan_entitlement_json(entitlement, [{privilege_code: "max", value: 50}]))
      end
    end

    context "with an unknown feature code" do
      let(:feature_code) { "unknown" }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("feature")
      end
    end

    context "with a feature the catalog plan does not grant" do
      let(:feature_code) { create(:feature, organization:, code: "api").code }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("feature")
      end
    end

    context "with a feature granted by another catalog plan" do
      let(:feature_code) { "api" }

      before do
        api = create(:feature, organization:, code: "api")
        create(:entitlement, :catalog_plan, organization:, catalog_plan: create(:catalog_plan, organization:, code: "other"), feature: api)
      end

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("feature")
      end
    end

    context "with a discarded entitlement" do
      before { entitlement.discard! }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("feature")
      end
    end

    context "with an entitlement of a discarded feature" do
      before { feature.discard! }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("feature")
        expect(entitlement.reload).not_to be_discarded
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

    [
      ["limit", "1"],
      ["page", "1"],
      ["per_page", "1"],
      ["after", "x"],
      ["before", "x"],
      ["include_total_count", "true"]
    ].each do |name, value|
      context "with the #{name} pagination parameter" do
        let(:query) { "?#{name}=#{value}" }

        it "returns a not_paginated error" do
          request

          expect(response).to have_http_status(:bad_request)
          expect(json).to eq(code: "invalid_pagination_parameter", details: [{code: "not_paginated", field: name, meta: {}}])
        end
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
      let(:plan_code) { "shared" }

      before do
        other_organization = create(:organization)
        other_plan = create(:catalog_plan, organization: other_organization, code: "shared")
        other_feature = create(:feature, organization: other_organization, code: "seats")
        create(:entitlement, :catalog_plan, organization: other_organization, catalog_plan: other_plan, feature: other_feature)
      end

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("plan")
      end
    end

    context "with a deleted catalog plan" do
      let(:catalog_plan) { create(:catalog_plan, organization:, code: "premium", deleted_at: Time.current) }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("plan")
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

  describe "DELETE /api/v2/plans/:plan_code/entitlements/:code" do
    subject(:request) { delete_with_token(organization, "/api/v2/plans/#{plan_code}/entitlements/#{feature_code}#{query}") }

    let(:plan_code) { catalog_plan.code }
    let(:feature_code) { feature.code }
    let(:query) { "" }
    let(:entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature:) }
    let(:value) { create(:entitlement_value, organization:, entitlement:, privilege:, value: "30") }
    let(:other_plan) { create(:catalog_plan, organization:, code: "other") }
    let(:other_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan: other_plan, feature:) }
    let(:other_value) { create(:entitlement_value, organization:, entitlement: other_entitlement, privilege:, value: "40") }

    before do
      value
      other_value
      allow(Utils::ActivityLog).to receive(:produce).and_call_original
      # The per-entitlement events are behind the entitlement_events flag, see "without the entitlement_events flag".
      organization.enable_feature_flag!(:entitlement_events)
    end

    shared_examples "a refused remove" do
      it "discards nothing" do
        request

        expect(entitlement.reload).not_to be_discarded
        expect(value.reload).to have_attributes(value: "30", deleted_at: nil)
        expect(SendWebhookJob).not_to have_been_enqueued
      end
    end

    include_examples "requires API permission", "plan", "write"

    # In a context of its own: the :bullet hook registers on the group of the example, so it would reach
    # the examples that run after it, such as the one whose stubbed service leaves the preload unused.
    context "with an entitlement granted by the catalog plan" do
      # Two values, so that a query per value would be caught.
      let(:min_privilege) { create(:privilege, organization:, feature:, code: "min", name: nil, value_type: "integer") }

      before { create(:entitlement_value, organization:, entitlement:, privilege: min_privilege, value: "5") }

      it "removes it and renders it with its last values and its deletion time", :bullet do
        request

        expect(response).to have_http_status(:success)
        # `match` rather than `eq`, so that the values compose with match_array: the whole body is still compared.
        expect(json).to match(
          plan_entitlement: plan_entitlement_json(entitlement, match_array([{privilege_code: "max", value: 30}, {privilege_code: "min", value: 5}]))
        )
        expect(json[:plan_entitlement][:deleted_at]).to be_present
        expect(entitlement.reload).to be_discarded
        expect(value.reload).to be_discarded
      end
    end

    context "without the entitlement_events flag" do
      before { organization.disable_feature_flag!(:entitlement_events) }

      it "removes the entitlement, logs nothing and sends no webhook" do
        expect { request }.not_to have_enqueued_job(SendWebhookJob)

        expect(response).to have_http_status(:success)
        expect(entitlement.reload).to be_discarded
        expect(Utils::ActivityLog).not_to have_received(:produce)
      end
    end

    it "no longer lists the entitlement and keeps it on another catalog plan" do
      request
      get_with_token(organization, "/api/v2/plans/#{catalog_plan.code}/entitlements")

      expect(json).to eq(plan_entitlements: [])
      expect(other_entitlement.reload).not_to be_discarded
      expect(other_value.reload).to have_attributes(value: "40", deleted_at: nil)
    end

    it "sends one plan_entitlement.deleted webhook after commit, with the values it held, and no plan.updated webhook" do
      expect { request }.to have_enqueued_job_after_commit(SendWebhookJob)
        .with("plan_entitlement.deleted", entitlement, {values: [{privilege_code: "max", value: 30}]}).exactly(:once)

      expect(response).to have_http_status(:success)
      expect(SendWebhookJob).to have_been_enqueued.exactly(:once)
    end

    it "produces one plan_entitlement.deleted activity log and no plan.updated" do
      request

      expect(Utils::ActivityLog).to have_received(:produce)
        .with(
          entitlement, "plan_entitlement.deleted", after_commit: true,
          changes: {"values" => [[{privilege_code: "max", value: 30}], nil]},
          activity_object: hash_including(lago_id: entitlement.id, values: [{privilege_code: "max", value: 30}])
        ).once
      expect(Utils::ActivityLog).to have_received(:produce).once
    end

    context "with a feature code containing a dot" do
      let(:feature) { create(:feature, organization:, code: "seats.v2", name: "Seats", description: nil) }

      it "removes the entitlement" do
        request

        expect(response).to have_http_status(:success)
        expect(json[:plan_entitlement][:feature_code]).to eq("seats.v2")
        expect(entitlement.reload).to be_discarded
      end
    end

    context "with an unknown feature code" do
      let(:feature_code) { "unknown" }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("feature")
      end

      include_examples "a refused remove"
    end

    context "with a feature the catalog plan does not grant" do
      let(:feature_code) { "api" }
      let(:api_entitlement) do
        create(:entitlement, :catalog_plan, organization:, catalog_plan: other_plan, feature: create(:feature, organization:, code: "api"))
      end

      before { api_entitlement }

      it "returns not found and keeps the entitlement of the other catalog plan" do
        request

        expect(response).to be_v2_not_found_error("feature")
        expect(api_entitlement.reload).not_to be_discarded
      end

      include_examples "a refused remove"
    end

    context "when the service fails" do
      before do
        allow(Entitlement::PlanEntitlementDestroyService).to receive(:call)
          .and_return(Entitlement::PlanEntitlementDestroyService::Result.new.not_found_failure!(resource: "plan"))
      end

      it "renders the failure" do
        request

        expect(response).to be_v2_not_found_error("plan")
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

      include_examples "a refused remove"
    end

    [
      ["limit", "1"],
      ["page", "1"],
      ["after", "x"],
      ["include_total_count", "true"]
    ].each do |name, value|
      context "with the #{name} pagination parameter" do
        let(:query) { "?#{name}=#{value}" }

        it "returns a not_paginated error" do
          request

          expect(response).to have_http_status(:bad_request)
          expect(json).to eq(code: "invalid_pagination_parameter", details: [{code: "not_paginated", field: name, meta: {}}])
        end

        include_examples "a refused remove"
      end
    end

    context "with an unknown plan code" do
      let(:plan_code) { "unknown" }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("plan")
      end

      include_examples "a refused remove"
    end

    context "with the catalog plan of another organization" do
      let(:plan_code) { "shared" }
      let(:other_organization) { create(:organization) }
      let(:foreign_entitlement) do
        create(
          :entitlement, :catalog_plan,
          organization: other_organization,
          catalog_plan: create(:catalog_plan, organization: other_organization, code: "shared"),
          feature: create(:feature, organization: other_organization, code: "seats")
        )
      end

      before { foreign_entitlement }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("plan")
        expect(foreign_entitlement.reload).not_to be_discarded
      end

      include_examples "a refused remove"
    end

    context "with a legacy plan code" do
      let(:plan_code) { "legacy" }
      let(:legacy_entitlement) { create(:entitlement, organization:, plan: create(:plan, organization:, code: "legacy"), feature:) }

      before { legacy_entitlement }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("plan")
        expect(legacy_entitlement.reload).not_to be_discarded
      end

      include_examples "a refused remove"
    end

    context "with a deleted catalog plan" do
      let(:catalog_plan) { create(:catalog_plan, organization:, code: "premium", deleted_at: Time.current) }

      it "returns not found" do
        request

        expect(response).to be_v2_not_found_error("plan")
      end

      include_examples "a refused remove"
    end

    context "without the product catalog", product_catalog: false do
      it "returns feature_unavailable" do
        request

        expect(response).to have_http_status(:forbidden)
        expect(json).to eq(code: "feature_unavailable", details: [])
      end

      include_examples "a refused remove"
    end
  end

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

  describe "DELETE /api/v2/plans/:plan_code/entitlements/:feature_code/values/:privilege_code" do
    subject(:request) do
      delete_with_token(organization, "/api/v2/plans/#{plan_code}/entitlements/#{feature_code}/values/#{privilege_code}#{query}")
    end

    let(:plan_code) { catalog_plan.code }
    let(:feature_code) { feature.code }
    let(:privilege_code) { privilege.code }
    let(:query) { "" }
    let(:other_privilege) { create(:privilege, organization:, feature:, code: "label", name: nil, value_type: "string") }
    let(:value) { create(:entitlement_value, organization:, entitlement:, privilege:, value: "60") }
    let(:other_value) { create(:entitlement_value, organization:, entitlement:, privilege: other_privilege, value: "gold") }

    before do
      value
      other_value
      allow(Utils::ActivityLog).to receive(:produce).and_call_original
    end

    include_examples "requires API permission", "plan", "write"

    it "removes the value, keeps the others and renders the entitlement" do
      created_at = entitlement.updated_at

      travel_to(1.hour.from_now) do
        request
      end

      expect(response).to have_http_status(:success)
      expect(json).to eq(plan_entitlement: entitlement_json(entitlement, [{privilege_code: "label", value: "gold"}]))
      expect(entitlement.reload.updated_at).to be > created_at
      expect(value.reload).to be_discarded
      expect(other_value.reload).not_to be_discarded
    end

    context "with the entitlement_events flag" do
      before do
        organization.enable_feature_flag!(:entitlement_events)
        allow(Utils::ActivityLog).to receive(:available?).and_return(true)
      end

      it "sends one plan_entitlement.updated webhook and activity log" do
        expect { request }.to have_enqueued_job_after_commit(SendWebhookJob)
          .with("plan_entitlement.updated", entitlement).exactly(:once)

        expect(response).to have_http_status(:success)
        expect(Utils::ActivityLog).to have_received(:produce).with(
          entitlement, "plan_entitlement.updated", after_commit: true,
          changes: {
            "values" => [
              match_array([{privilege_code: "max", value: 60}, {privilege_code: "label", value: "gold"}]),
              [{privilege_code: "label", value: "gold"}]
            ]
          },
          activity_object: hash_including(lago_id: entitlement.id, values: [{privilege_code: "label", value: "gold"}])
        ).once
        expect(Utils::ActivityLog).to have_received(:produce).once
      end
    end

    it "sends nothing without the entitlement_events flag" do
      expect { request }.not_to have_enqueued_job(SendWebhookJob)

      expect(response).to have_http_status(:success)
      expect(Utils::ActivityLog).not_to have_received(:produce)
    end

    context "when the value was already removed" do
      it "returns not found on a second identical request" do
        request
        expect(response).to have_http_status(:success)

        delete_with_token(organization, "/api/v2/plans/#{plan_code}/entitlements/#{feature_code}/values/#{privilege_code}")

        expect(response).to be_v2_not_found_error("entitlement_value")
      end
    end

    context "with a privilege of the feature that the plan sets no value for" do
      let(:value) { nil }

      before { privilege }

      it "returns not found and writes nothing" do
        expect { request }.not_to change(Entitlement::EntitlementValue.kept, :count)

        expect(response).to be_v2_not_found_error("entitlement_value")
      end
    end

    context "with a value of another catalog plan on the same feature and privilege" do
      let(:other_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan: create(:catalog_plan, organization:), feature:) }
      let(:foreign_value) { create(:entitlement_value, organization:, entitlement: other_entitlement, privilege:, value: "10") }

      before { foreign_value }

      it "removes only the value of the requested plan" do
        request

        expect(response).to have_http_status(:success)
        expect(value.reload).to be_discarded
        expect(foreign_value.reload).not_to be_discarded
      end
    end

    context "with codes containing a dot and a slash" do
      let(:catalog_plan) { create(:catalog_plan, organization:, code: "a.b") }
      let(:feature) { create(:feature, organization:, code: "seats/v2", name: "Seats", description: nil) }
      let(:privilege) { create(:privilege, organization:, feature:, code: "max.users", name: nil, value_type: "integer") }

      it "removes the value" do
        request

        expect(response).to have_http_status(:success)
        expect(json).to eq(plan_entitlement: entitlement_json(entitlement, [{privilege_code: "label", value: "gold"}]))
        expect(value.reload).to be_discarded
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

      before { allow(Entitlement::PlanEntitlementPrivilegeDestroyService).to receive(:call).and_call_original }

      it "returns not found without calling the service" do
        request

        expect(response).to be_v2_not_found_error("plan")
        expect(Entitlement::PlanEntitlementPrivilegeDestroyService).not_to have_received(:call)
      end
    end

    context "with a feature the plan does not grant" do
      let(:feature_code) { create(:feature, organization:, code: "storage").code }

      it "returns not found and removes nothing" do
        expect { request }.not_to change(Entitlement::EntitlementValue.kept, :count)

        expect(response).to be_v2_not_found_error("feature")
      end
    end

    context "with a discarded feature" do
      before { feature.discard! }

      it "returns not found and removes nothing" do
        expect { request }.not_to change(Entitlement::EntitlementValue.kept, :count)

        expect(response).to be_v2_not_found_error("feature")
      end
    end

    context "with a privilege the feature lacks" do
      let(:privilege_code) { "unknown" }

      it "returns not found and removes nothing" do
        expect { request }.not_to change(Entitlement::EntitlementValue.kept, :count)

        expect(response).to be_v2_not_found_error("privilege")
      end
    end

    context "with a privilege of another feature" do
      let(:privilege_code) do
        create(:privilege, organization:, feature: create(:feature, organization:, code: "storage"), code: "quota").code
      end

      it "returns not found and removes nothing" do
        expect { request }.not_to change(Entitlement::EntitlementValue.kept, :count)

        expect(response).to be_v2_not_found_error("privilege")
      end
    end

    context "with a discarded privilege" do
      before { privilege.discard! }

      it "returns not found and removes nothing" do
        expect { request }.not_to change(Entitlement::EntitlementValue.kept, :count)

        expect(response).to be_v2_not_found_error("privilege")
      end
    end

    context "with expands" do
      let(:query) { "?expands[]=feature" }

      it "returns expand_not_supported" do
        expect { request }.not_to change(Entitlement::EntitlementValue.kept, :count)

        expect(response).to have_http_status(:bad_request)
        expect(json).to eq(
          code: "expand_not_supported",
          details: [{code: "not_expandable", field: "expands", meta: {invalid_values: ["feature"]}}]
        )
      end
    end

    context "with a pagination parameter" do
      let(:query) { "?limit=1" }

      it "returns a not_paginated error and removes nothing" do
        expect { request }.not_to change(Entitlement::EntitlementValue.kept, :count)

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
        delete "/api/v2/plans/#{plan_code}/entitlements/#{feature_code}/values/#{privilege_code}"

        expect(response).to have_http_status(:unauthorized)
      end
    end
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

  # The v2 render of a plan entitlement, with its datetimes to the microsecond as native v2 renders them.
  def plan_entitlement_json(entitlement, values)
    entitlement = Entitlement::Entitlement.with_discarded.find(entitlement.id)

    {
      lago_id: entitlement.id,
      plan_code: entitlement.catalog_plan&.code,
      feature_code: entitlement.feature.code,
      values:,
      created_at: entitlement.created_at.iso8601(6),
      updated_at: entitlement.updated_at.iso8601(6),
      deleted_at: entitlement.deleted_at&.iso8601(6)
    }
  end
end
