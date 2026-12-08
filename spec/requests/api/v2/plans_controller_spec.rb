# frozen_string_literal: true

require "rails_helper"

RSpec.describe Api::V2::PlansController do
  let_it_be(:organization, refind: true) { create_default(:organization, feature_flags: ["product_catalog"]) }
  let(:plan_keys) { %i[lago_id name invoice_display_name code description currency created_at deleted_at] }

  describe "POST /api/v2/plans" do
    subject { post_with_token(organization, "/api/v2/plans", {plan: create_params}) }

    let(:create_params) { {name: "Growth", code: "growth", currency: "USD"} }

    include_examples "requires API permission", "plan", "write"

    it "creates a catalog plan" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:plan][:code]).to eq("growth")
      expect(json[:plan][:currency]).to eq("USD")
      expect(json[:plan]).not_to have_key(:interval)
      expect(json[:plan]).not_to have_key(:amount_cents)
      expect(CatalogPlan.find(json[:plan][:lago_id])).to be_present
    end

    context "with expand" do
      subject { post_with_token(organization, "/api/v2/plans?expands[]=taxes", {plan: create_params}) }

      it "creates nothing, as only show expands" do
        expect { subject }.not_to change(CatalogPlan, :count)

        expect(response).to have_http_status(:bad_request)
        expect(json[:code]).to eq("expand_not_supported")
        expect(json[:details]).to eq([{code: "action_not_expandable", field: "expands", meta: {invalid_values: %w[taxes]}}])
      end
    end

    context "with metadata and its expansion" do
      subject { post_with_token(organization, "/api/v2/plans?expands[]=metadata", {plan: create_params}) }

      let(:create_params) { {name: "Growth", code: "growth", currency: "USD", metadata: {crm_id: "123"}} }

      it "creates nothing, as only show expands" do
        expect { subject }.not_to change(CatalogPlan, :count)

        expect(response).to have_http_status(:bad_request)
        expect(json[:details]).to eq([{code: "action_not_expandable", field: "expands", meta: {invalid_values: %w[metadata]}}])
      end
    end

    context "with expands[]=entitlements" do
      subject { post_with_token(organization, "/api/v2/plans?expands[]=entitlements", {plan: create_params}) }

      it "creates nothing, as only show expands" do
        expect { subject }.not_to change(CatalogPlan, :count)

        expect(response).to have_http_status(:bad_request)
        expect(json[:details]).to eq([{code: "action_not_expandable", field: "expands", meta: {invalid_values: %w[entitlements]}}])
      end
    end

    context "with metadata" do
      let(:create_params) { {name: "Growth", code: "growth", currency: "USD", metadata: {"crm_id" => "123", "tier" => nil, "" => "blank key"}} }

      it "stores it with string keys and returns the plan without it" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:plan].keys).to eq(plan_keys)
        expect(CatalogPlan.find(json[:plan][:lago_id]).metadata.value).to eq("crm_id" => "123", "tier" => nil, "" => "blank key")
      end
    end

    context "with metadata at its limits" do
      # 50 keys: one of 100 characters holding 255 characters, and 49 short ones.
      let(:metadata) { {"k" * 100 => "v" * 255, **Array.new(49) { ["key_#{it}", "value"] }.to_h} }
      let(:create_params) { {name: "Growth", code: "growth", currency: "USD", metadata:} }

      it "stores it as sent" do
        subject

        expect(response).to have_http_status(:success)
        expect(CatalogPlan.find(json[:plan][:lago_id]).metadata.value).to eq(metadata)
      end
    end

    context "when the plan wrapper is not an object" do
      subject { post_with_token(organization, "/api/v2/plans", {plan: "abc"}) }

      it "returns the missing parameter error and creates nothing" do
        expect { subject }.not_to change(CatalogPlan, :count)

        expect(response).to have_http_status(:bad_request)
        expect(json).to eq(code: "missing_parameter", details: [{code: "missing", field: "plan", meta: {}}])
      end
    end

    context "with empty metadata" do
      let(:create_params) { {name: "Growth", code: "growth", currency: "USD", metadata: {}} }

      it "stores an empty object" do
        subject

        expect(response).to have_http_status(:success)
        expect(CatalogPlan.find(json[:plan][:lago_id]).metadata.value).to eq({})
      end
    end

    context "with null metadata" do
      let(:create_params) { {name: "Growth", code: "growth", currency: "USD", metadata: nil} }

      it "creates the plan without metadata" do
        subject

        expect(response).to have_http_status(:success)
        expect(CatalogPlan.find(json[:plan][:lago_id]).metadata).to be_nil
      end
    end

    {
      "a string" => "abc",
      "an empty string" => "",
      "an array" => %w[crm_id 123],
      "false" => false,
      "51 keys" => Array.new(51) { ["key_#{it}", "value"] }.to_h,
      "a 256-character value" => {crm_id: "a" * 256},
      "a 101-character key" => {"k" * 101 => "value"},
      "a number value" => {crm_id: 123},
      "a nested object value" => {crm_id: {id: "123"}}
    }.each do |description, metadata|
      context "with #{description} as metadata" do
        let(:create_params) { {name: "Growth", code: "growth", currency: "USD", metadata:} }

        it "refuses the metadata and creates no plan" do
          expect { subject }.not_to change(CatalogPlan, :count)

          expect(response).to have_http_status(:unprocessable_entity)
          expect(json[:details]).to eq([{code: "value_is_invalid", field: "metadata", meta: {}}])
        end
      end
    end

    context "with taxes" do
      let(:tax1) { create(:tax, organization:) }
      let(:tax2) { create(:tax, organization:) }
      let(:create_params) do
        {name: "Growth", code: "growth", currency: "USD", tax_codes: [tax1.code, tax2.code]}
      end

      it "assigns the taxes, which a show then expands" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:plan].keys).to eq(plan_keys)
        expect(CatalogPlan.find(json[:plan][:lago_id]).taxes).to match_array([tax1, tax2])

        get_with_token(organization, "/api/v2/plans/growth", {expands: %w[taxes]})

        expect(json[:plan][:taxes].pluck(:code)).to match_array([tax1.code, tax2.code])
      end
    end

    context "when the payload is invalid" do
      let(:create_params) { {name: "Growth", code: "growth", currency: "INVALID"} }

      it "returns the validation error on the currency field" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
        expect(json[:details]).to eq([{code: "value_is_invalid", field: "currency", meta: {}}])
      end
    end

    context "when the organization is not on the product catalog", product_catalog: false do
      let(:organization) { create(:organization) }

      it "returns a forbidden error" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json[:code]).to eq("feature_unavailable")
      end
    end
  end

  describe "PUT /api/v2/plans/:code" do
    subject { put_with_token(organization, "/api/v2/plans/#{catalog_plan.code}", {plan: {name: "After"}}) }

    let(:catalog_plan) { create(:catalog_plan, organization:) }

    include_examples "requires API permission", "plan", "write"

    it "updates the plan" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:plan][:name]).to eq("After")
    end

    context "with expands[]=entitlements" do
      subject { put_with_token(organization, "/api/v2/plans/#{catalog_plan.code}?expands[]=entitlements", {plan: {name: "After"}}) }

      it "updates nothing, as only show expands" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:details]).to eq([{code: "action_not_expandable", field: "expands", meta: {invalid_values: %w[entitlements]}}])
        expect(catalog_plan.reload.name).not_to eq("After")
      end
    end

    context "with taxes" do
      subject do
        put_with_token(
          organization,
          "/api/v2/plans/#{catalog_plan.code}",
          {plan: {tax_codes: [tax.code]}}
        )
      end

      let(:tax) { create(:tax, organization:) }

      it "assigns the taxes and returns the plan without them" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:plan].keys).to eq(plan_keys)
        expect(catalog_plan.reload.taxes).to eq([tax])
      end
    end

    context "when the plan does not exist" do
      subject { put_with_token(organization, "/api/v2/plans/unknown", {plan: {name: "After"}}) }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("plan")
      end
    end

    context "when the plan wrapper is not an object" do
      subject { put_with_token(organization, "/api/v2/plans/#{catalog_plan.code}", {plan: "abc"}) }

      let(:catalog_plan) { create(:catalog_plan, organization:, name: "Before") }

      it "returns the missing parameter error and leaves the plan unchanged" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json).to eq(code: "missing_parameter", details: [{code: "missing", field: "plan", meta: {}}])
        expect(catalog_plan.reload.name).to eq("Before")
      end
    end

    context "with metadata" do
      subject { put_with_token(organization, "/api/v2/plans/#{catalog_plan.code}", {plan: update_params}) }

      let(:update_params) { {metadata: {tier: "silver"}} }

      before { create(:item_metadata, owner: catalog_plan, organization:, value: {"crm_id" => "123"}) }

      it "replaces it and returns the plan without it" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:plan].keys).to eq(plan_keys)

        get_with_token(organization, "/api/v2/plans/#{catalog_plan.code}", {expands: %w[metadata]})
        expect(json[:plan][:metadata]).to eq(tier: "silver")
      end

      it "sends one plan.updated carrying the new metadata" do
        perform_enqueued_jobs(only: SendWebhookJob) { subject }

        expect(Webhook.where(webhook_type: "plan.updated").sole.payload.dig("plan", "metadata")).to eq("tier" => "silver")
      end

      context "when it is sent with PATCH" do
        subject { patch_with_token(organization, "/api/v2/plans/#{catalog_plan.code}", {plan: update_params}) }

        it "replaces it rather than merging it" do
          subject

          expect(response).to have_http_status(:success)
          expect(catalog_plan.reload.metadata.value).to eq("tier" => "silver")
        end
      end

      context "when it is omitted" do
        let(:update_params) { {name: "Renamed"} }

        it "keeps it" do
          subject

          expect(response).to have_http_status(:success)
          expect(catalog_plan.reload.metadata.value).to eq("crm_id" => "123")
        end
      end

      context "when it is empty" do
        let(:update_params) { {metadata: {}} }

        it "stores an empty object" do
          subject

          expect(response).to have_http_status(:success)
          expect(catalog_plan.reload.metadata.value).to eq({})
        end
      end

      context "when it is null" do
        let(:update_params) { {metadata: nil} }

        it "removes it" do
          subject

          expect(response).to have_http_status(:success)
          expect(catalog_plan.reload.metadata).to be_nil
        end
      end

      {
        "a string" => "abc",
        "an array" => %w[crm_id 123],
        "a number value" => {a: 1}
      }.each do |description, metadata|
        context "with #{description} as metadata next to a name" do
          let(:update_params) { {name: "Renamed", metadata:} }

          it "refuses the metadata and changes nothing" do
            subject

            expect(response).to have_http_status(:unprocessable_entity)
            expect(json[:details]).to eq([{code: "value_is_invalid", field: "metadata", meta: {}}])
            expect(catalog_plan.reload.name).not_to eq("Renamed")
            expect(catalog_plan.metadata.value).to eq("crm_id" => "123")
            expect(SendWebhookJob).not_to have_been_enqueued
          end
        end
      end

      context "when the plan is attached to a contract" do
        before { create(:contract, organization:, customer: create(:customer, organization:), catalog_plan:) }

        it "replaces it" do
          subject

          expect(response).to have_http_status(:success)
          expect(catalog_plan.reload.metadata.value).to eq("tier" => "silver")
        end

        context "with a currency change" do
          let(:update_params) { {currency: "USD", metadata: {tier: "silver"}} }

          it "refuses it as plan_locked and keeps the metadata" do
            subject

            expect(response).to have_http_status(:unprocessable_entity)
            expect(json[:details]).to eq([{code: "plan_locked", field: "plan", meta: {}}])
            expect(catalog_plan.reload.metadata.value).to eq("crm_id" => "123")
          end
        end
      end

      context "when the plan was deleted before the request" do
        before { catalog_plan.discard! }

        it "returns a not found error" do
          subject

          expect(response).to be_v2_not_found_error("plan")
        end
      end
    end
  end

  describe "GET /api/v2/plans/:code" do
    subject { get_with_token(organization, "/api/v2/plans/#{catalog_plan.code}", params) }

    let(:catalog_plan) { create(:catalog_plan, organization:) }
    let(:params) { {} }
    let(:tax) { create(:tax, organization:) }
    let(:linked_at) { Time.current }
    let(:flat_payload) do
      {
        lago_id: catalog_plan.id,
        name: catalog_plan.name,
        invoice_display_name: catalog_plan.invoice_display_name,
        code: catalog_plan.code,
        description: catalog_plan.description,
        currency: catalog_plan.currency,
        created_at: catalog_plan.created_at.iso8601(6),
        deleted_at: nil
      }
    end

    before { create(:plan_applied_tax, :catalog_plan, catalog_plan:, tax:, organization:, created_at: linked_at) }

    include_examples "requires API permission", "plan", "read"

    it "returns the flat plan, without its taxes" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:plan]).to eq(flat_payload)
    end

    context "with expands[]=taxes" do
      let(:params) { {expands: %w[taxes]} }
      let(:created_at) { Time.zone.parse("2026-09-28T10:00:00.000001Z") }
      let(:tax) { create(:tax, organization:, created_at: created_at - 1.day) }
      let(:linked_at) { created_at - 1.second }
      # Two taxes created before `tax` but linked after it, at the same microsecond with ascending
      # ids, so that only the link order, then the id tiebreak, gives the list.
      let(:tied_links) do
        Array.new(2) { SecureRandom.uuid }.sort.map do |id|
          create(:plan_applied_tax, :catalog_plan, id:, catalog_plan:, organization:, tax: create(:tax, organization:, created_at: created_at - 2.days), created_at:)
        end
      end
      let(:discarded_tax) { create(:tax, organization:) }

      # Next to taxes that the plan may not show.
      before do
        tied_links
        create(:plan_applied_tax, :catalog_plan, catalog_plan:, tax: discarded_tax, organization:)
        # Discarded directly: Taxes::DestroyService would delete the link as well.
        discarded_tax.discard!
        create(:plan_applied_tax, :catalog_plan, catalog_plan: create(:catalog_plan, organization:), organization:)
      end

      def tax_payload(tax)
        {
          lago_id: tax.id,
          name: tax.name,
          code: tax.code,
          rate: tax.rate,
          description: tax.description,
          created_at: tax.created_at.iso8601(6),
          updated_at: tax.updated_at.iso8601(6),
          deleted_at: nil
        }
      end

      it "embeds its kept taxes, latest linked first" do
        subject

        listed = [*tied_links.reverse.map(&:tax), tax]

        expect(response).to have_http_status(:success)
        expect(json[:plan]).to eq(flat_payload.merge(taxes: listed.map { tax_payload(it) }))
      end
    end

    context "with expands[]=metadata" do
      let(:params) { {expands: %w[metadata]} }

      context "when the plan has metadata" do
        before { create(:item_metadata, owner: catalog_plan, organization:, value: {"crm_id" => "123", "tier" => nil}) }

        it "embeds it" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:plan]).to eq(flat_payload.merge(metadata: {crm_id: "123", tier: nil}))
        end
      end

      context "when the plan has empty metadata" do
        before { create(:item_metadata, owner: catalog_plan, organization:, value: {}) }

        it "embeds an empty object" do
          subject

          expect(json[:plan]).to eq(flat_payload.merge(metadata: {}))
        end
      end

      context "when the plan has no metadata" do
        before { create(:item_metadata, owner: create(:catalog_plan, organization:), organization:, value: {"crm_id" => "other"}) }

        it "embeds null" do
          subject

          expect(json[:plan]).to eq(flat_payload.merge(metadata: nil))
        end
      end

      context "when the plan was deleted" do
        before do
          create(:item_metadata, owner: catalog_plan, organization:, value: {"crm_id" => "123"})
          CatalogPlans::DestroyService.call!(catalog_plan:)
        end

        it "returns a not found error" do
          subject

          expect(response).to be_v2_not_found_error("plan")
        end
      end

      context "with expands[]=taxes too" do
        let(:params) { {expands: %w[metadata taxes]} }

        before { create(:item_metadata, owner: catalog_plan, organization:, value: {"crm_id" => "123"}) }

        it "embeds both, taxes first" do
          subject

          expect(json[:plan].keys.last(2)).to eq(%i[taxes metadata])
          expect(json[:plan][:taxes].pluck(:lago_id)).to eq([tax.id])
          expect(json[:plan][:metadata]).to eq(crm_id: "123")
        end
      end
    end

    context "with expands[]=entitlements" do
      let(:params) { {expands: %w[entitlements]} }
      let(:seats) { create(:feature, organization:, code: "seats") }
      let(:sso) { create(:feature, organization:, code: "sso") }
      let(:max_privilege) { create(:privilege, :integer_type, organization:, feature: seats, code: "max", created_at: 2.days.ago) }
      let(:region_privilege) { create(:privilege, :string_type, organization:, feature: seats, code: "region", created_at: 1.day.ago) }
      let(:enabled_privilege) { create(:privilege, :boolean_type, organization:, feature: sso, code: "enabled") }
      let(:seats_entitlement) do
        create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: seats, created_at: Time.zone.parse("2026-09-02T10:00:00.123456Z"))
      end
      let(:sso_entitlement) do
        create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: sso, created_at: Time.zone.parse("2026-09-01T10:00:00.654321Z"))
      end
      let(:seats_payload) do
        # Newest privilege first, cast by privilege type.
        entitlement_payload(seats_entitlement, "seats", [{privilege_code: "region", value: "eu"}, {privilege_code: "max", value: 50}])
      end
      let(:sso_payload) { entitlement_payload(sso_entitlement, "sso", [{privilege_code: "enabled", value: true}]) }

      before do
        # Created before the seats one, but older: only the newest-first order lists it last.
        sso_entitlement
        create(:entitlement_value, organization:, entitlement: seats_entitlement, privilege: max_privilege, value: "50")
        create(:entitlement_value, organization:, entitlement: seats_entitlement, privilege: region_privilege, value: "eu")
        create(:entitlement_value, organization:, entitlement: sso_entitlement, privilege: enabled_privilege, value: "true")
      end

      def entitlement_payload(entitlement, feature_code, values)
        {
          lago_id: entitlement.id,
          plan_code: catalog_plan.code,
          feature_code:,
          values:,
          created_at: entitlement.created_at.iso8601(6),
          updated_at: entitlement.updated_at.iso8601(6),
          deleted_at: nil
        }
      end

      it "embeds its entitlements last, newest first, without N+1 queries", :bullet do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:plan]).to eq(flat_payload.merge(entitlements: [seats_payload, sso_payload]))
        expect(json[:plan].keys.last).to eq(:entitlements)
      end

      context "with entitlements the plan may not show" do
        let(:legacy) { create(:feature, organization:, code: "legacy") }
        let(:burst_privilege) { create(:privilege, :integer_type, organization:, feature: seats, code: "burst") }

        before do
          create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: create(:feature, organization:, code: "removed")).discard!
          create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: legacy)
          legacy.discard!
          create(:entitlement_value, organization:, entitlement: seats_entitlement, privilege: burst_privilege, value: "5")
          burst_privilege.discard!
          create(:entitlement, :catalog_plan, organization:, catalog_plan: create(:catalog_plan, organization:), feature: create(:feature, organization:, code: "other"))
        end

        it "leaves out discarded entitlements, those of a discarded feature or another plan, and values of a discarded privilege" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:plan]).to eq(flat_payload.merge(entitlements: [seats_payload, sso_payload]))
        end
      end

      context "when the plan has no entitlements" do
        let(:seats_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan: create(:catalog_plan, organization:), feature: seats) }
        let(:sso_entitlement) { create(:entitlement, :catalog_plan, organization:, catalog_plan: create(:catalog_plan, organization:), feature: sso) }

        it "embeds an empty list" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:plan]).to eq(flat_payload.merge(entitlements: []))
        end
      end

      context "without the expansion" do
        let(:params) { {} }

        it "returns the flat plan, without its entitlements" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:plan]).to eq(flat_payload)
        end
      end
    end

    context "with an unknown expansion" do
      let(:params) { {expands: %w[taxes applied_rate_cards]} }

      it "returns an invalid expand error listing the allowed expansions" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:code]).to eq("invalid_expand")
        expect(json[:details]).to eq([{code: "invalid_expand", field: "expands", meta: {invalid_values: %w[applied_rate_cards], allowed_values: %w[taxes metadata entitlements]}}])
      end
    end

    context "when the plan does not exist" do
      subject { get_with_token(organization, "/api/v2/plans/unknown") }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("plan")
      end
    end
  end

  describe "GET /api/v2/plans" do
    subject { get_with_token(organization, "/api/v2/plans", params) }

    let(:params) { {} }
    let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }
    let!(:catalog_plan) { create(:catalog_plan, organization:) }

    include_examples "requires API permission", "plan", "read"

    it "lists the organization catalog plans" do
      create(:catalog_plan)

      subject

      expect(response).to have_http_status(:success)
      expect(json[:plans].map { it[:lago_id] }).to eq([catalog_plan.id])
      expect(json[:plans].first[:currency]).to eq(catalog_plan.currency)
      expect(json[:plans].first.keys).to eq(plan_keys)
      expect(json[:meta]).to eq(next_cursor: nil, prev_cursor: nil)
    end

    context "with scoping params" do
      let(:rate_card) { create(:rate_card, organization:) }
      let(:params) { {rate_card_id: [rate_card.id]} }

      before do
        create(:catalog_plan, organization:)
        create(:plan_rate_card, organization:, catalog_plan:, rate_card:)
      end

      it "lists the plans holding those rate cards" do
        subject

        expect(json[:plans].map { it[:lago_id] }).to eq([catalog_plan.id])
      end
    end

    context "with a search term" do
      let(:params) { {search_term: catalog_plan.code} }

      before { create(:catalog_plan, organization:) }

      it "lists the plans matching it" do
        subject

        expect(json[:plans].map { it[:lago_id] }).to eq([catalog_plan.id])
      end
    end

    it "lists the plans without their taxes" do
      create(:plan_applied_tax, :catalog_plan, catalog_plan:, organization:)

      subject

      expect(json[:plans].sole.keys).to eq(plan_keys)
    end

    context "with expands[]=taxes" do
      let(:params) { {expands: %w[taxes]} }

      it "returns an expand error, as only show expands" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:code]).to eq("expand_not_supported")
        expect(json[:details]).to eq([{code: "action_not_expandable", field: "expands", meta: {invalid_values: %w[taxes]}}])
      end
    end

    context "with expands[]=metadata" do
      let(:params) { {expands: %w[metadata]} }

      before { create(:item_metadata, owner: catalog_plan, organization:, value: {"crm_id" => "123"}) }

      it "returns an expand error, as only show expands" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:details]).to eq([{code: "action_not_expandable", field: "expands", meta: {invalid_values: %w[metadata]}}])
      end
    end

    it_behaves_like "a cursor paginated v2 endpoint", collection: :plans, model: CatalogPlan do
      let(:paginated_path) { "/api/v2/plans" }
      let(:create_paginated_record) { ->(created_at) { create(:catalog_plan, organization:, created_at:) } }
    end

    it_behaves_like "a v2 list filtered on created_at", collection: :plans do
      let(:filtered_path) { "/api/v2/plans" }
      let(:create_filtered_record) { ->(created_at) { create(:catalog_plan, organization:, created_at:) } }
    end

    context "when the organization is not on the product catalog", product_catalog: false do
      let(:organization) { create(:organization) }

      it "returns a forbidden error" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json[:code]).to eq("feature_unavailable")
      end
    end
  end

  # A plan created through this surface is a CatalogPlan, and the nested
  # applied_rate_cards routes resolve their parent from catalog_plans too, so
  # the create-then-attach flow works end to end.
  describe "attaching a rate card to a catalog plan" do
    let(:rate_card) { create(:rate_card, organization:, currency: "USD") }

    it "attaches the rate card to the plan created here" do
      post_with_token(organization, "/api/v2/plans", {plan: {name: "Growth", code: "growth", currency: "USD"}})
      expect(response).to have_http_status(:success)

      post_with_token(
        organization,
        "/api/v2/plans/growth/applied_rate_cards",
        {applied_rate_card: {rate_card_code: rate_card.code}}
      )

      expect(response).to have_http_status(:success)
      expect(json[:applied_rate_card][:plan_code]).to eq("growth")
      expect(json[:applied_rate_card][:rate_card_code]).to eq(rate_card.code)
    end
  end
end
