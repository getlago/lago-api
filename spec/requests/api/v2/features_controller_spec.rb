# frozen_string_literal: true

require "rails_helper"

RSpec.describe Api::V2::FeaturesController do
  let(:organization) { create(:organization) }

  describe "GET /api/v2/features" do
    subject { get_with_token(organization, "/api/v2/features", params) }

    let(:params) { {} }
    let(:older) do
      create(
        :feature,
        organization:,
        code: "seats",
        name: "Seats",
        description: "Number of seats",
        created_at: Time.zone.parse("2026-10-01T08:30:00.123456Z"),
        updated_at: Time.zone.parse("2026-10-02T09:00:00.654321Z")
      )
    end
    let(:newer) do
      create(
        :feature,
        organization:,
        code: "storage",
        name: "Storage",
        description: nil,
        created_at: Time.zone.parse("2026-10-05T10:00:00.000001Z"),
        updated_at: Time.zone.parse("2026-10-05T10:00:00.000001Z")
      )
    end

    before do
      older
      newer
    end

    include_examples "requires API permission", "feature", "read"

    it "returns the v2 features, newest first" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:features]).to eq([
        {
          lago_id: newer.id,
          code: "storage",
          name: "Storage",
          description: nil,
          created_at: "2026-10-05T10:00:00.000001Z",
          updated_at: "2026-10-05T10:00:00.000001Z",
          deleted_at: nil
        },
        {
          lago_id: older.id,
          code: "seats",
          name: "Seats",
          description: "Number of seats",
          created_at: "2026-10-01T08:30:00.123456Z",
          updated_at: "2026-10-02T09:00:00.654321Z",
          deleted_at: nil
        }
      ])
      expect(json[:meta]).to eq(next_cursor: nil, prev_cursor: nil)
    end

    context "when a feature has privileges" do
      before { create(:privilege, feature: older, organization:) }

      it "does not render the privileges" do
        subject

        expect(json[:features].map { it.keys }).to all(eq(%i[lago_id code name description created_at updated_at deleted_at]))
      end
    end

    context "with a discarded feature and a feature of another organization" do
      let(:discarded) { create(:feature, organization:, deleted_at: Time.current) }
      let(:other) { create(:feature) }

      before do
        discarded
        other
      end

      it "lists neither" do
        subject

        expect(json[:features].map { it[:lago_id] }).to eq([newer.id, older.id])
      end
    end

    it_behaves_like "a cursor paginated v2 endpoint", collection: :features, model: Entitlement::Feature do
      let(:paginated_path) { "/api/v2/features" }
      let(:create_paginated_record) { ->(created_at) { create(:feature, organization:, created_at:) } }
    end

    it_behaves_like "a v2 list filtered on created_at", collection: :features do
      let(:filtered_path) { "/api/v2/features" }
      let(:create_filtered_record) { ->(created_at) { create(:feature, organization:, created_at:) } }
    end

    context "with a search term" do
      let(:by_code) { create(:feature, organization:, code: "match_code", name: "A", description: "A") }
      let(:by_name) { create(:feature, organization:, code: "b", name: "Match name", description: "B") }
      let(:by_description) { create(:feature, organization:, code: "c", name: "C", description: "has match inside") }
      let(:params) { {search_term: "match"} }

      before do
        by_code
        by_name
        by_description
      end

      it "returns the features whose code, name or description matches" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:features].map { it[:lago_id] }).to match_array([by_code.id, by_name.id, by_description.id])
      end
    end

    context "with an array search term" do
      let(:params) { {search_term: ["a", "b"]} }

      it "ignores it and returns every feature, newest first" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:features].map { it[:lago_id] }).to eq([newer.id, older.id])
      end
    end

    context "with a hash search term" do
      let(:params) { {search_term: {a: "b"}} }

      it "ignores it and returns every feature, newest first" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:features].map { it[:lago_id] }).to eq([newer.id, older.id])
      end
    end

    context "with an empty search term" do
      let(:params) { {search_term: ""} }

      it "returns every feature, newest first" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:features].map { it[:lago_id] }).to eq([newer.id, older.id])
      end
    end

    context "with a limit of 1" do
      let(:params) { {limit: 1} }

      it "walks the list forward and backward" do
        subject
        expect(json[:features].map { it[:lago_id] }).to eq([newer.id])
        expect(json[:meta][:prev_cursor]).to be_nil

        get_with_token(organization, "/api/v2/features", limit: 1, after: json[:meta][:next_cursor])
        expect(json[:features].map { it[:lago_id] }).to eq([older.id])
        expect(json[:meta][:next_cursor]).to be_nil

        get_with_token(organization, "/api/v2/features", limit: 1, before: json[:meta][:prev_cursor])
        expect(json[:features].map { it[:lago_id] }).to eq([newer.id])
      end
    end

    context "with include_total_count" do
      let(:params) { {limit: 1, include_total_count: true} }

      it "returns the total count" do
        subject

        expect(json[:meta][:total_count]).to eq(2)
      end
    end

    context "with an invalid cursor" do
      let(:params) { {after: "not-a-cursor!"} }

      it "returns a bad request" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:code]).to eq("invalid_pagination_cursor")
      end
    end

    context "with an invalid created_at bound" do
      let(:params) { {created_at_from: "not-a-date"} }

      it "returns an invalid_date validation error" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:code]).to eq("validation_errors")
        expect(json[:details]).to eq([{code: "invalid_date", field: "created_at_from", meta: {}}])
      end
    end

    context "with page pagination parameters" do
      let(:params) { {page: 1, per_page: 20} }

      it "rejects them as replaced by the cursor" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:details]).to eq([
          {code: "replaced_by_cursor", field: "page", meta: {}},
          {code: "replaced_by_cursor", field: "per_page", meta: {}}
        ])
      end
    end

    context "with expands[]=privileges" do
      let(:params) { {expands: ["privileges"]} }

      it "rejects the expansion, only the show action expands" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:code]).to eq("expand_not_supported")
        expect(json[:details]).to eq([{code: "action_not_expandable", field: "expands", meta: {invalid_values: ["privileges"]}}])
      end
    end

    context "without product catalog", product_catalog: false do
      it "returns feature unavailable" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json[:code]).to eq("feature_unavailable")
      end
    end
  end

  describe "GET /api/v2/features/:code" do
    subject { get_with_token(organization, "/api/v2/features/#{code}", params) }

    let(:params) { {} }
    let(:code) { "sso" }
    let(:feature) do
      create(
        :feature,
        organization:,
        code: "sso",
        name: "SSO",
        description: "Single sign-on",
        created_at: Time.zone.parse("2026-10-01T08:30:00.123456Z"),
        updated_at: Time.zone.parse("2026-10-02T09:00:00.654321Z")
      )
    end

    let(:privileges) { [create(:privilege, feature:, organization:, code: "provider", value_type: "string")] }

    before do
      feature
      privileges
    end

    include_examples "requires API permission", "feature", "read"

    it "returns the v2 feature without its privileges" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:feature]).to eq(
        lago_id: feature.id,
        code: "sso",
        name: "SSO",
        description: "Single sign-on",
        created_at: "2026-10-01T08:30:00.123456Z",
        updated_at: "2026-10-02T09:00:00.654321Z",
        deleted_at: nil
      )
      expect(json[:feature]).not_to have_key(:privileges)
    end

    context "with expands[]=privileges", bullet: {n_plus_one_query: true, unused_eager_loading: false} do
      let(:params) { {expands: ["privileges"]} }
      let(:base_time) { Time.zone.parse("2026-10-03T10:00:00.000001Z") }

      # Created out of order, and two of them at the same instant with ids against their insertion
      # order, so only created_at (newest first) then id gives this list.
      let(:select_privilege) do
        create(:privilege, feature:, organization:, code: "provider", name: "Provider", value_type: "select",
          config: {"select_options" => %w[okta google]}, created_at: base_time + 3.hours, updated_at: base_time + 4.hours)
      end
      let(:boolean_privilege) do
        create(:privilege, feature:, organization:, id: "ffffffff-0000-4000-8000-000000000002", code: "enforced",
          name: "Enforced", value_type: "boolean", created_at: base_time + 2.hours, updated_at: base_time + 2.hours)
      end
      let(:string_privilege) do
        create(:privilege, feature:, organization:, id: "00000000-0000-4000-8000-000000000001", code: "domain",
          name: nil, value_type: "string", created_at: base_time + 2.hours, updated_at: base_time + 2.hours)
      end
      let(:integer_privilege) do
        create(:privilege, feature:, organization:, code: "max_admins", name: "Max admins", value_type: "integer",
          created_at: base_time, updated_at: base_time)
      end

      let(:deleted_privilege) do
        create(:privilege, feature:, organization:, code: "legacy", deleted_at: Time.current, created_at: base_time - 1.day)
      end
      let(:other_privilege) do
        create(:privilege, feature: create(:feature, organization:, code: "other"), organization:, code: "other_priv")
      end
      let(:privileges) do
        [select_privilege, boolean_privilege, string_privilege, integer_privilege, deleted_privilege, other_privilege]
      end

      it "embeds the live privileges newest first, then by id" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:feature]).to eq(
          lago_id: feature.id,
          code: "sso",
          name: "SSO",
          description: "Single sign-on",
          created_at: "2026-10-01T08:30:00.123456Z",
          updated_at: "2026-10-02T09:00:00.654321Z",
          deleted_at: nil,
          privileges: [
            {
              lago_id: select_privilege.id,
              feature_code: "sso",
              code: "provider",
              name: "Provider",
              value_type: "select",
              select_options: %w[okta google],
              created_at: "2026-10-03T13:00:00.000001Z",
              updated_at: "2026-10-03T14:00:00.000001Z",
              deleted_at: nil
            },
            {
              lago_id: "00000000-0000-4000-8000-000000000001",
              feature_code: "sso",
              code: "domain",
              name: nil,
              value_type: "string",
              select_options: nil,
              created_at: "2026-10-03T12:00:00.000001Z",
              updated_at: "2026-10-03T12:00:00.000001Z",
              deleted_at: nil
            },
            {
              lago_id: "ffffffff-0000-4000-8000-000000000002",
              feature_code: "sso",
              code: "enforced",
              name: "Enforced",
              value_type: "boolean",
              select_options: nil,
              created_at: "2026-10-03T12:00:00.000001Z",
              updated_at: "2026-10-03T12:00:00.000001Z",
              deleted_at: nil
            },
            {
              lago_id: integer_privilege.id,
              feature_code: "sso",
              code: "max_admins",
              name: "Max admins",
              value_type: "integer",
              select_options: nil,
              created_at: "2026-10-03T10:00:00.000001Z",
              updated_at: "2026-10-03T10:00:00.000001Z",
              deleted_at: nil
            }
          ]
        )
      end
    end

    context "with expands[]=privileges on a feature without privileges" do
      let(:params) { {expands: ["privileges"]} }
      let(:privileges) { [] }

      it "renders an empty list" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:feature][:privileges]).to eq([])
      end
    end

    context "with an unknown expansion" do
      let(:params) { {expands: ["foo"]} }

      it "returns an invalid_expand error" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json).to eq(
          code: "invalid_expand",
          details: [
            {code: "invalid_expand", field: "expands", meta: {invalid_values: ["foo"], allowed_values: ["privileges"]}}
          ]
        )
      end
    end

    context "when the feature does not exist" do
      let(:code) { "unknown" }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("feature")
      end
    end

    context "when the feature belongs to another organization" do
      let(:code) { "other_sso" }

      before { create(:feature, organization: create(:organization), code: "other_sso") }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("feature")
      end
    end

    context "when the feature is deleted" do
      let(:feature) { create(:feature, organization:, code: "sso", deleted_at: Time.current) }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("feature")
      end
    end

    context "when the code contains a percent-encoded slash" do
      let(:code) { "seats%2Feu" }
      let(:feature) { create(:feature, organization:, code: "seats/eu") }

      it "returns the feature" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:feature]).to include(lago_id: feature.id, code: "seats/eu")
      end
    end

    context "when the code ends with /privileges" do
      let(:feature) { create(:feature, organization:, code: "seats/privileges") }
      let(:other_feature) { create(:feature, organization:, code: "seats") }

      before do
        other_feature
        create(:privilege, feature: other_feature, organization:, code: "max")
      end

      context "with the slash percent-encoded" do
        let(:code) { "seats%2Fprivileges" }

        it "returns the feature" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:feature]).to include(lago_id: feature.id, code: "seats/privileges")
        end
      end

      context "with the slash left as is" do
        let(:code) { "seats/privileges" }

        it "serves the privileges of the feature before the slash, not the feature" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:privileges].map { it[:code] }).to eq(%w[max])
          expect(json).not_to have_key(:feature)
        end
      end
    end

    context "without product catalog", product_catalog: false do
      it "returns feature unavailable" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json[:code]).to eq("feature_unavailable")
      end
    end
  end

  describe "POST /api/v2/features" do
    subject(:request) { post_with_token(organization, "/api/v2/features", params) }

    let(:feature_params) { {code: "seats", name: "Seats", description: "Number of seats"} }
    let(:params) { {feature: feature_params} }

    include_examples "requires API permission", "feature", "write"

    it "creates a feature without privileges and renders the v2 body" do
      travel_to(Time.zone.parse("2026-11-14T10:00:00.123456Z"), with_usec: true) do
        expect { request }
          .to change(organization.features, :count).by(1)
          .and not_change(Entitlement::Privilege, :count)
          .and have_enqueued_job_after_commit(SendWebhookJob).with("feature.created", instance_of(Entitlement::Feature)) # exactly once by default
      end

      feature = organization.features.sole
      expect(response).to have_http_status(:success)
      expect(json[:feature]).to eq(
        lago_id: feature.id,
        code: "seats",
        name: "Seats",
        description: "Number of seats",
        created_at: "2026-11-14T10:00:00.123456Z",
        updated_at: "2026-11-14T10:00:00.123456Z",
        deleted_at: nil
      )
      expect(Utils::ActivityLog).to have_produced("feature.created").after_commit.with(feature)
    end

    context "with privileges of each value type" do
      let(:feature_params) do
        super().merge(
          privileges: [
            {code: "max", name: "Max", value_type: "integer"},
            {code: "label", name: "Label", value_type: "string"},
            {code: "enabled", value_type: "boolean", select_options: ["ignored"]},
            {code: "plan", name: "Plan", value_type: "select", select_options: ["basic", "pro"]}
          ]
        )
      end

      it "creates the feature and every privilege, and renders no privileges without expands" do
        travel_to(Time.zone.parse("2026-11-14T10:00:00.123456Z"), with_usec: true) do
          expect { request }
            .to change(organization.features, :count).by(1)
            .and change(organization.privileges, :count).by(4)
            .and have_enqueued_job_after_commit(SendWebhookJob).with("feature.created", instance_of(Entitlement::Feature)) # exactly once by default
        end

        feature = organization.features.sole
        expect(response).to have_http_status(:success)
        expect(json[:feature]).to eq(
          lago_id: feature.id,
          code: "seats",
          name: "Seats",
          description: "Number of seats",
          created_at: "2026-11-14T10:00:00.123456Z",
          updated_at: "2026-11-14T10:00:00.123456Z",
          deleted_at: nil
        )
        expect(feature.privileges.map { [it.code, it.name, it.value_type, it.config] }).to match_array([
          ["max", "Max", "integer", {}],
          ["label", "Label", "string", {}],
          ["enabled", nil, "boolean", {}],
          ["plan", "Plan", "select", {"select_options" => ["basic", "pro"]}]
        ])
        expect(Utils::ActivityLog).to have_produced("feature.created").after_commit.with(feature)
      end

      context "with expands[]=privileges" do
        subject(:request) { post_with_token(organization, "/api/v2/features?expands[]=privileges", params) }

        it "embeds the created privileges in the v2 shape" do
          travel_to(Time.zone.parse("2026-11-14T10:00:00.123456Z"), with_usec: true) { request }

          feature = organization.features.sole
          privilege_ids = feature.privileges.to_h { [it.code, it.id] }
          expect(response).to have_http_status(:success)
          expect(json[:feature].except(:privileges)).to eq(
            lago_id: feature.id,
            code: "seats",
            name: "Seats",
            description: "Number of seats",
            created_at: "2026-11-14T10:00:00.123456Z",
            updated_at: "2026-11-14T10:00:00.123456Z",
            deleted_at: nil
          )
          timestamps = {created_at: "2026-11-14T10:00:00.123456Z", updated_at: "2026-11-14T10:00:00.123456Z", deleted_at: nil}
          expect(json[:feature][:privileges]).to match_array([
            {lago_id: privilege_ids["max"], feature_code: "seats", code: "max", name: "Max", value_type: "integer", select_options: nil, **timestamps},
            {lago_id: privilege_ids["label"], feature_code: "seats", code: "label", name: "Label", value_type: "string", select_options: nil, **timestamps},
            {lago_id: privilege_ids["enabled"], feature_code: "seats", code: "enabled", name: nil, value_type: "boolean", select_options: nil, **timestamps},
            {lago_id: privilege_ids["plan"], feature_code: "seats", code: "plan", name: "Plan", value_type: "select", select_options: ["basic", "pro"], **timestamps}
          ])
        end
      end
    end

    context "with an unknown expansion" do
      subject(:request) { post_with_token(organization, "/api/v2/features?expands[]=foo", params) }

      it "returns an invalid_expand error and creates nothing" do
        expect { request }.not_to change(Entitlement::Feature, :count)

        expect(response).to have_http_status(:bad_request)
        expect(json).to eq(
          code: "invalid_expand",
          details: [
            {code: "invalid_expand", field: "expands", meta: {invalid_values: ["foo"], allowed_values: ["privileges"]}}
          ]
        )
      end
    end

    context "with 50 privileges" do
      let(:feature_params) { super().merge(privileges: Array.new(50) { |i| {code: "priv_#{i}", value_type: "boolean"} }) }

      it "creates the feature with its 50 privileges" do
        expect { request }.to change(organization.privileges, :count).by(50)

        expect(response).to have_http_status(:success)
      end
    end

    context "with 51 privileges" do
      let(:feature_params) { super().merge(privileges: Array.new(51) { |i| {code: "priv_#{i}", value_type: "boolean"} }) }

      it "returns too_many_privileges on privileges and creates nothing" do
        expect { request }
          .to not_change(Entitlement::Feature, :count)
          .and not_change(Entitlement::Privilege, :count)
          .and not_have_enqueued_job(SendWebhookJob)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(
          code: "validation_errors",
          details: [{code: "too_many_privileges", field: "privileges", meta: {max_items: 50}}]
        )
      end
    end

    {
      "a blank code" => [{code: "", value_type: "string"}, "privileges[1].code", "value_is_mandatory"],
      "a name too long" => [{code: "b", name: "a" * 256, value_type: "string"}, "privileges[1].name", "value_is_too_long", {max_length: 255}],
      "an unknown value_type" => [{code: "b", value_type: "float"}, "privileges[1].value_type", "value_is_invalid"],
      "a list as value_type" => [{code: "b", value_type: ["integer"]}, "privileges[1].value_type", "value_is_invalid"],
      "an object as value_type" => [{code: "b", value_type: {x: 1}}, "privileges[1].value_type", "value_is_invalid"],
      "a list as code" => [{code: ["b"], value_type: "string"}, "privileges[1].code", "value_is_invalid"],
      "a non-string code" => [{code: 1}, "privileges[1].code", "value_is_invalid"],
      "an object as name" => [{code: "b", name: {x: 1}, value_type: "string"}, "privileges[1].name", "value_is_invalid"],
      "a select without select_options" => [{code: "b", value_type: "select"}, "privileges[1].select_options", "invalid_format"],
      "a select with empty select_options" => [{code: "b", value_type: "select", select_options: []}, "privileges[1].select_options", "invalid_format"],
      "a select with a string as select_options" => [{code: "b", value_type: "select", select_options: "pro"}, "privileges[1].select_options", "invalid_format"],
      "a select with a number in select_options" => [{code: "b", value_type: "select", select_options: [1]}, "privileges[1].select_options", "invalid_format"],
      "a code repeated once stripped" => [{code: " max ", value_type: "string"}, "privileges[1].code", "value_already_exist"]
    }.each do |label, (invalid_privilege, field, code, meta)|
      context "with a privilege with #{label}" do
        let(:feature_params) { super().merge(privileges: [{code: "max", value_type: "integer"}, invalid_privilege]) }

        it "returns #{code} on #{field} and creates nothing" do
          expect { request }
            .to not_change(Entitlement::Feature, :count)
            .and not_change(Entitlement::Privilege, :count)
            .and not_have_enqueued_job(SendWebhookJob)

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(code: "validation_errors", details: [{code:, field:, meta: meta || {}}])
        end
      end
    end

    {"no value_type" => {code: "b"}, "a null value_type" => {code: "b", value_type: nil}}.each do |label, privilege|
      context "with a privilege with #{label}" do
        let(:feature_params) { super().merge(privileges: [privilege]) }

        it "creates the privilege with the string value_type" do
          expect { request }.to change(organization.privileges, :count).by(1)

          expect(response).to have_http_status(:success)
          expect(organization.privileges.sole.value_type).to eq("string")
        end
      end
    end

    {
      "a string" => "max",
      "a single object" => {code: "max", value_type: "integer"},
      "an object with numeric keys" => {"0" => {code: "a", value_type: "string"}, "1" => {code: "b", value_type: "string"}}
    }.each do |label, privileges|
      context "when privileges is #{label}" do
        let(:feature_params) { super().merge(privileges:) }

        it "returns value_is_invalid on privileges and creates nothing" do
          expect { request }
            .to not_change(Entitlement::Feature, :count)
            .and not_change(Entitlement::Privilege, :count)

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(code: "validation_errors", details: [{code: "value_is_invalid", field: "privileges", meta: {}}])
        end
      end
    end

    {"no code" => {value_type: "string"}, "a blank code" => {code: " ", value_type: "string"}}.each do |label, privilege|
      context "with two privileges with #{label}" do
        let(:feature_params) { super().merge(privileges: [privilege, privilege]) }

        it "returns value_is_mandatory on the code of the first one and creates nothing" do
          expect { request }
            .to not_change(Entitlement::Feature, :count)
            .and not_change(Entitlement::Privilege, :count)

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(code: "validation_errors", details: [{code: "value_is_mandatory", field: "privileges[0].code", meta: {}}])
        end
      end
    end

    context "with two privileges with the same non-string code" do
      let(:feature_params) { super().merge(privileges: [{code: 1}, {code: 1}]) }

      it "returns value_is_invalid on the code of the first one and creates nothing" do
        expect { request }
          .to not_change(Entitlement::Feature, :count)
          .and not_change(Entitlement::Privilege, :count)
          .and not_have_enqueued_job(SendWebhookJob)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "value_is_invalid", field: "privileges[0].code", meta: {}}])
      end
    end

    {
      "a non-string code between two equal codes" => [[{code: "a"}, {code: 1}, {code: "a"}], "privileges[1].code"],
      "a non-string code and a non-string name" => [[{code: 1, name: 2}], "privileges[0].code"]
    }.each do |label, (privileges, field)|
      context "with privileges with #{label}" do
        let(:feature_params) { super().merge(privileges:) }

        it "returns value_is_invalid on #{field} only and creates nothing" do
          expect { request }
            .to not_change(Entitlement::Feature, :count)
            .and not_change(Entitlement::Privilege, :count)
            .and not_have_enqueued_job(SendWebhookJob)

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(code: "validation_errors", details: [{code: "value_is_invalid", field:, meta: {}}])
        end
      end
    end

    context "when an item of privileges is not an object" do
      let(:feature_params) { super().merge(privileges: ["s", {code: "b", value_type: "string"}]) }

      it "returns value_is_invalid on that item and creates nothing" do
        expect { request }
          .to not_change(Entitlement::Feature, :count)
          .and not_change(Entitlement::Privilege, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "value_is_invalid", field: "privileges[0]", meta: {}}])
      end
    end

    {"an empty object" => {}, "an empty list" => [], "null" => nil}.each do |label, privileges|
      context "when privileges is #{label}" do
        let(:feature_params) { super().merge(privileges:) }

        it "creates the feature without privileges" do
          expect { request }
            .to change(organization.features, :count).by(1)
            .and not_change(Entitlement::Privilege, :count)

          expect(response).to have_http_status(:success)
          expect(json[:feature]).not_to have_key(:privileges)
        end
      end
    end

    context "when the feature root is missing" do
      let(:params) { feature_params }

      it "returns the v2 missing parameter error" do
        expect { request }.not_to change(Entitlement::Feature, :count)

        expect(response).to have_http_status(:bad_request)
        expect(json).to eq(code: "missing_parameter", details: [{code: "missing", field: "feature", meta: {}}])
      end
    end

    context "when the feature root is a string" do
      let(:params) { {feature: "seats"} }

      it "returns the v2 missing parameter error" do
        expect { request }.not_to change(Entitlement::Feature, :count)

        expect(response).to have_http_status(:bad_request)
        expect(json).to eq(code: "missing_parameter", details: [{code: "missing", field: "feature", meta: {}}])
      end
    end

    [["a number", 123], ["a boolean", true]].each do |label, code|
      context "with code as #{label}" do
        let(:feature_params) { super().merge(code:) }

        it "returns value_is_invalid on code and creates nothing" do
          expect { request }.not_to change(Entitlement::Feature, :count)

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(code: "validation_errors", details: [{code: "value_is_invalid", field: "code", meta: {}}])
        end
      end
    end

    context "with a blank code" do
      let(:feature_params) { super().merge(code: "") }

      it "returns a validation error" do
        request

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "value_is_mandatory", field: "code", meta: {}}])
      end
    end

    context "when the code is already used in the organization" do
      before { create(:feature, organization:, code: "seats") }

      it "returns a validation error" do
        expect { request }.not_to change(Entitlement::Feature, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "value_already_exist", field: "code", meta: {}}])
      end
    end

    context "when the code is used by another organization" do
      before { create(:feature, organization: create(:organization), code: "seats") }

      it "creates the feature" do
        expect { request }.to change(organization.features, :count).by(1)

        expect(response).to have_http_status(:success)
        expect(json[:feature][:code]).to eq("seats")
      end
    end

    context "with keys that are not permitted" do
      let(:posted_id) { SecureRandom.uuid }
      let(:feature_params) { super().merge(lago_id: posted_id, id: posted_id, foo: "bar") }

      it "ignores them and creates the feature" do
        expect { request }.to change(organization.features, :count).by(1)

        feature = organization.features.sole
        expect(response).to have_http_status(:success)
        expect(feature.id).not_to eq(posted_id)
        expect(json[:feature]).to eq(
          lago_id: feature.id,
          code: "seats",
          name: "Seats",
          description: "Number of seats",
          created_at: feature.created_at.iso8601(6),
          updated_at: feature.updated_at.iso8601(6),
          deleted_at: nil
        )
      end
    end

    context "with a code and a name over 255 characters" do
      let(:feature_params) { super().merge(code: "a" * 256, name: "b" * 256) }

      it "returns a validation error with the maximum length" do
        request

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(
          code: "validation_errors",
          details: [
            {code: "value_is_too_long", field: "code", meta: {max_length: 255}},
            {code: "value_is_too_long", field: "name", meta: {max_length: 255}}
          ]
        )
      end
    end

    context "with a description over 600 characters" do
      let(:feature_params) { super().merge(description: "c" * 601) }

      it "returns a validation error with the maximum length" do
        request

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(
          code: "validation_errors",
          details: [{code: "value_is_too_long", field: "description", meta: {max_length: 600}}]
        )
      end
    end

    context "without product catalog", product_catalog: false do
      it "returns feature unavailable" do
        expect { request }.not_to change(Entitlement::Feature, :count)

        expect(response).to have_http_status(:forbidden)
        expect(json[:code]).to eq("feature_unavailable")
      end
    end
  end

  describe "PUT /api/v2/features/:code" do
    subject(:request) { send("#{verb}_with_token", organization, "/api/v2/features/#{code}", params) }

    let(:verb) { :put }
    let(:code) { "seats" }
    let(:feature_params) { {name: "Renamed", description: "Number of user seats"} }
    let(:params) { {feature: feature_params} }
    let(:feature) do
      travel_to(Time.zone.parse("2026-11-01T08:00:00.654321Z"), with_usec: true) do
        create(:feature, organization:, code: "seats", name: "Seats", description: "Number of seats")
      end
    end

    before { feature }

    include_examples "requires API permission", "feature", "write"

    it "updates the name and the description and renders the v2 body" do
      travel_to(Time.zone.parse("2026-11-14T10:00:00.123456Z"), with_usec: true) do
        expect { request }
          .to have_enqueued_job_after_commit(SendWebhookJob).with("feature.updated", instance_of(Entitlement::Feature)) # exactly once by default
      end

      expect(response).to have_http_status(:success)
      expect(json[:feature]).to eq(
        lago_id: feature.id,
        code: "seats",
        name: "Renamed",
        description: "Number of user seats",
        created_at: "2026-11-01T08:00:00.654321Z",
        updated_at: "2026-11-14T10:00:00.123456Z",
        deleted_at: nil
      )
      expect(feature.reload).to have_attributes(name: "Renamed", description: "Number of user seats")
      expect(Utils::ActivityLog).to have_produced("feature.updated").after_commit.with(feature)
    end

    %i[put patch].each do |http_verb|
      context "with #{http_verb.upcase} and only the description" do
        let(:verb) { http_verb }
        let(:feature_params) { {description: "Number of user seats"} }

        it "updates only the description" do
          travel_to(Time.zone.parse("2026-11-14T10:00:00.123456Z"), with_usec: true) do
            expect { request }
              .to have_enqueued_job_after_commit(SendWebhookJob).with("feature.updated", instance_of(Entitlement::Feature))
          end

          expect(response).to have_http_status(:success)
          expect(json[:feature]).to eq(
            lago_id: feature.id,
            code: "seats",
            name: "Seats",
            description: "Number of user seats",
            created_at: "2026-11-01T08:00:00.654321Z",
            updated_at: "2026-11-14T10:00:00.123456Z",
            deleted_at: nil
          )
        end
      end

      context "with #{http_verb.upcase} on a feature with privileges and entitlement values" do
        let(:verb) { http_verb }
        let(:feature_params) { {name: "Renamed"} }
        let(:privilege) { create(:privilege, feature:, organization:, code: "max", value_type: "integer") }
        let(:entitlement_value) do
          create(:entitlement_value, privilege:, entitlement: create(:entitlement, feature:, organization:), organization:, value: "10")
        end

        before { entitlement_value }

        it "keeps the privileges and their values" do
          request

          expect(response).to have_http_status(:success)
          expect(json[:feature][:name]).to eq("Renamed")
          expect(feature.reload.privileges).to eq([privilege])
          expect(privilege.reload.deleted_at).to be_nil
          expect(entitlement_value.reload.deleted_at).to be_nil
        end
      end
    end

    context "when the code contains a slash" do
      let(:code) { "seats/eu" }
      let(:feature) { create(:feature, organization:, code: "seats/eu", name: "Seats") }

      it "updates that feature, not a privilege" do
        request

        expect(response).to have_http_status(:success)
        expect(json[:feature]).to include(lago_id: feature.id, code: "seats/eu", name: "Renamed")
      end
    end

    context "with a code in the body" do
      let(:feature_params) { super().merge(code: "other") }

      it "ignores the code" do
        request

        expect(response).to have_http_status(:success)
        expect(json[:feature]).to include(lago_id: feature.id, code: "seats", name: "Renamed")
        expect(feature.reload.code).to eq("seats")
      end
    end

    context "with a null name" do
      let(:feature_params) { {name: nil} }

      it "clears the name" do
        request

        expect(response).to have_http_status(:success)
        expect(json[:feature]).to include(name: nil, description: "Number of seats")
        expect(feature.reload.name).to be_nil
      end
    end

    context "with privileges in the body" do
      let(:feature_params) do
        super().merge(privileges: [{code: "max", name: "Renamed max", value_type: "integer"}, {code: "gb", value_type: "integer"}])
      end
      let(:privilege) { create(:privilege, feature:, organization:, code: "max", name: "Maximum", value_type: "integer") }

      before { privilege }

      it "ignores them and updates the feature" do
        expect { request }.not_to change(Entitlement::Privilege, :count)

        expect(response).to have_http_status(:success)
        expect(json[:feature]).to include(name: "Renamed")
        expect(privilege.reload).to have_attributes(name: "Maximum", deleted_at: nil)
        expect(feature.privileges.pluck(:code)).to eq(%w[max])
      end
    end

    context "when the feature root is missing" do
      let(:params) { feature_params }

      it "returns the v2 missing parameter error" do
        request

        expect(response).to have_http_status(:bad_request)
        expect(json).to eq(code: "missing_parameter", details: [{code: "missing", field: "feature", meta: {}}])
        expect(feature.reload.name).to eq("Seats")
      end
    end

    context "when the feature root is a string" do
      let(:params) { {feature: "Renamed"} }

      it "returns the v2 missing parameter error" do
        request

        expect(response).to have_http_status(:bad_request)
        expect(json).to eq(code: "missing_parameter", details: [{code: "missing", field: "feature", meta: {}}])
        expect(feature.reload.name).to eq("Seats")
      end
    end

    context "with a name over 255 characters" do
      let(:feature_params) { {name: "b" * 256} }

      it "returns a validation error with the maximum length" do
        request

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(
          code: "validation_errors",
          details: [{code: "value_is_too_long", field: "name", meta: {max_length: 255}}]
        )
      end
    end

    context "with a description over 600 characters" do
      let(:feature_params) { {description: "c" * 601} }

      it "returns a validation error with the maximum length" do
        request

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(
          code: "validation_errors",
          details: [{code: "value_is_too_long", field: "description", meta: {max_length: 600}}]
        )
      end
    end

    context "with an unknown code" do
      let(:code) { "unknown" }

      it "returns a not found error" do
        request

        expect(response).to be_v2_not_found_error("feature")
      end
    end

    context "with a feature of another organization" do
      let(:feature) { create(:feature, organization: create(:organization), code: "seats", name: "Seats") }

      it "returns a not found error" do
        request

        expect(response).to be_v2_not_found_error("feature")
        expect(feature.reload.name).to eq("Seats")
      end
    end

    context "with a discarded feature" do
      let(:feature) { create(:feature, organization:, code: "seats", name: "Seats", deleted_at: Time.current) }

      it "returns a not found error" do
        request

        expect(response).to be_v2_not_found_error("feature")
      end
    end

    context "without product catalog", product_catalog: false do
      it "returns feature unavailable" do
        request

        expect(response).to have_http_status(:forbidden)
        expect(json[:code]).to eq("feature_unavailable")
        expect(feature.reload.name).to eq("Seats")
      end
    end
  end

  describe "DELETE /api/v2/features/:code" do
    subject { delete_with_token(organization, "/api/v2/features/#{code}") }

    let(:code) { "seats" }
    let(:feature) do
      create(
        :feature,
        organization:,
        code: "seats",
        name: "Seats",
        description: "Number of seats",
        created_at: Time.zone.parse("2026-10-01T08:30:00.123456Z"),
        updated_at: Time.zone.parse("2026-10-02T09:00:00.654321Z")
      )
    end

    before { feature }

    include_examples "requires API permission", "feature", "write"

    it "discards the feature and renders it with the v2 body" do
      travel_to(Time.zone.parse("2026-11-16T10:00:00Z")) { subject }

      expect(response).to have_http_status(:success)
      expect(json[:feature]).to eq(
        lago_id: feature.id,
        code: "seats",
        name: "Seats",
        description: "Number of seats",
        created_at: "2026-10-01T08:30:00.123456Z",
        updated_at: "2026-11-16T10:00:00.000000Z",
        deleted_at: "2026-11-16T10:00:00.000000Z"
      )
      expect(feature.reload).to be_discarded
    end

    it "answers the v2 not found error on a later show and a second delete" do
      subject
      expect(response).to have_http_status(:success)

      get_with_token(organization, "/api/v2/features/seats")
      expect(response).to be_v2_not_found_error("feature")

      delete_with_token(organization, "/api/v2/features/seats")
      expect(response).to be_v2_not_found_error("feature")
    end

    context "when the feature has privileges and is granted by plans" do
      let(:privilege) { create(:privilege, feature:, organization:, code: "max", value_type: "integer") }
      let(:plan_entitlement) { create(:entitlement, feature:, organization:, plan: create(:plan, organization:)) }
      let(:plan_value) { create(:entitlement_value, entitlement: plan_entitlement, privilege:, organization:, value: 10) }
      let(:catalog_entitlement) do
        create(:entitlement, :catalog_plan, feature:, organization:, catalog_plan: create(:catalog_plan, organization:))
      end
      let(:catalog_value) { create(:entitlement_value, entitlement: catalog_entitlement, privilege:, organization:, value: 5) }

      before do
        plan_value
        catalog_value
      end

      it "discards the privileges, entitlements and values, and sends feature.deleted once" do
        expect { subject }.to have_enqueued_job_after_commit(SendWebhookJob).with("feature.deleted", feature).exactly(:once)

        expect(response).to have_http_status(:success)
        expect(Utils::ActivityLog).to have_produced("feature.deleted").after_commit.with(feature)
        expect([privilege, plan_entitlement, plan_value, catalog_entitlement, catalog_value].map { it.reload.deleted_at }).to all(be_present)
      end
    end

    context "when the feature does not exist" do
      let(:code) { "unknown" }

      it "returns the v2 not found error" do
        subject

        expect(response).to be_v2_not_found_error("feature")
      end
    end

    context "when the feature belongs to another organization" do
      let(:feature) { create(:feature, organization: create(:organization), code: "seats") }

      it "returns the v2 not found error and keeps the feature" do
        subject

        expect(response).to be_v2_not_found_error("feature")
        expect(feature.reload).not_to be_discarded
      end
    end

    context "with expands[]=privileges" do
      subject { delete_with_token(organization, "/api/v2/features/#{code}", {expands: ["privileges"]}) }

      it "rejects the expansion and keeps the feature" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:code]).to eq("expand_not_supported")
        expect(json[:details]).to eq([{code: "action_not_expandable", field: "expands", meta: {invalid_values: ["privileges"]}}])
        expect(feature.reload).not_to be_discarded
      end
    end

    context "without product catalog", product_catalog: false do
      it "returns feature unavailable and keeps the feature" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json[:code]).to eq("feature_unavailable")
        expect(feature.reload).not_to be_discarded
      end
    end
  end
end
