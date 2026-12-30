# frozen_string_literal: true

require "rails_helper"

RSpec.describe Api::V2::ContractRateCardsController do
  let_it_be(:organization, refind: true) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:, currency: "EUR") }
  let_it_be(:rate_card) { create(:rate_card, organization:, currency: "EUR") }

  let(:contract) { create(:contract, :pending, organization:, customer:) }
  let(:flat_keys) do
    %i[
      lago_id external_contract_id rate_card_code product_code product_filter_code units scheduled_units effective_date billing_anchor_date billing_scope next_billing_at
      created_at updated_at deleted_at scheduled_units_effective_at
    ]
  end

  describe "POST /api/v2/contracts/:external_id/applied_rate_cards" do
    subject { post_with_token(organization, "/api/v2/contracts/#{external_id}/applied_rate_cards", {applied_rate_card: create_params}) }

    let(:external_id) { contract.external_id }
    let(:create_params) { {rate_card_code: rate_card.code, units: "10"} }

    include_examples "requires API permission", "contract_rate_card", "write"

    context "when a nested phase override specifies pricing_group_keys" do
      let(:create_params) do
        override = {rate_model: "standard", rate_properties: {amount: "5", pricing_group_keys: ["region"]}}
        super().merge(rate_phases: [{code: "default", position: 1, rate_override: override}])
      end

      it "rejects the override without attaching the rate card" do
        expect { subject }.not_to change(ContractRateCard, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:details]).to eq([{code: "not_allowed_on_rate", field: "rate_phases[0].rate_override.rate_properties.pricing_group_keys", meta: {}}])
      end
    end

    it "attaches the rate card to the contract with a default rate phase" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:applied_rate_card][:lago_id]).to be_present
      expect(json[:applied_rate_card][:external_contract_id]).to eq(contract.external_id)
      expect(json[:applied_rate_card][:rate_card_code]).to eq(rate_card.code)
      expect(json[:applied_rate_card][:billing_scope]).to eq("cycle")
      expect(json[:applied_rate_card].keys).to eq(flat_keys)
      expect(ContractRateCard.find(json[:applied_rate_card][:lago_id]).rate_phases.count).to eq(1)
    end

    context "with segment billing" do
      let(:create_params) { super().merge(billing_scope: "segment") }

      it "attaches the card with the requested scope" do
        subject
        expect(response).to have_http_status(:ok)
        expect(json[:applied_rate_card][:billing_scope]).to eq("segment")
        expect(contract.applied_rate_cards.sole.billing_scope).to eq("segment")
      end
    end

    context "with an unknown billing scope" do
      let(:create_params) { super().merge(billing_scope: "unknown") }

      it "rejects the card" do
        expect { subject }.not_to change(ContractRateCard, :count)
        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:details]).to eq([{field: "billing_scope", code: "value_is_invalid", meta: {}}])
      end
    end

    context "with an explicitly null billing scope" do
      let(:create_params) { super().merge(billing_scope: nil) }

      it "uses cycle billing and keeps the supplied units" do
        subject

        expect(response).to have_http_status(:ok)
        expect(json[:applied_rate_card][:billing_scope]).to eq("cycle")
        expect(contract.applied_rate_cards.sole).to have_attributes(billing_scope: "cycle")
        expect(contract.applied_rate_cards.sole.terms.sole.units).to eq(10)
      end
    end

    context "when the contract does not exist" do
      let(:external_id) { "unknown" }

      it "returns a not found error" do
        subject
        expect(response).to be_v2_not_found_error("contract")
      end
    end

    context "when the contract is a draft" do
      let(:contract) { create(:contract, :draft, organization:, customer:, started_at: 1.month.ago) }

      it "attaches the rate card, even with a start that has passed" do
        subject

        expect(response).to have_http_status(:success)
        expect(contract.applied_rate_cards.sole.rate_card).to eq(rate_card)
        expect(contract.reload).to be_draft
      end
    end

    context "when the rate card does not exist" do
      let(:create_params) { {rate_card_code: "unknown"} }

      it "returns a not found error" do
        subject
        expect(response).to be_v2_not_found_error("rate_card")
      end
    end

    context "when the contract is active" do
      let(:customer) { create(:customer, organization:, currency: "EUR", timezone: "America/New_York") }
      let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 9, 1, 12)) }

      # 02:00 UTC on Nov 10 is still Nov 9 in New York.
      around { |example| travel_to(Time.utc(2026, 11, 10, 2)) { example.run } }

      it "attaches the card from today in the customer's timezone" do
        subject

        expect(response).to have_http_status(:ok)
        expect(json[:applied_rate_card]).to include(effective_date: "2026-11-09", billing_anchor_date: "2026-09-01")
        expect(contract.reload).to be_active
      end

      context "with a start_date and a billing_anchor_date" do
        let(:create_params) { super().merge(start_date: "2026-12-15", billing_anchor_date: "2026-11-20") }

        it "attaches the card from that date with that anchor" do
          subject

          expect(response).to have_http_status(:ok)
          expect(json[:applied_rate_card]).to include(effective_date: "2026-12-15", billing_anchor_date: "2026-11-20")
        end
      end

      context "with a start_date before the contract start" do
        let(:create_params) { super().merge(start_date: "2026-08-31") }

        it "starts the card on the contract's start day" do
          subject

          expect(response).to have_http_status(:ok)
          expect(json[:applied_rate_card]).to include(effective_date: "2026-09-01")
        end
      end

      context "with a start_date after the contract's planned end" do
        let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 9, 1, 12), ended_at: Time.utc(2026, 12, 1)) }
        let(:create_params) { super().merge(start_date: "2026-12-15") }

        it "attaches the card without a billing clock" do
          subject

          expect(response).to have_http_status(:ok)
          expect(json[:applied_rate_card]).to include(effective_date: "2026-12-15", next_billing_at: nil)
        end
      end

      context "with a malformed start_date" do
        let(:create_params) { super().merge(start_date: "2026-11-15T00:00:00Z") }

        it "rejects the card" do
          expect { subject }.not_to change(ContractRateCard, :count)
          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:details]).to eq([{field: "start_date", code: "value_is_invalid", meta: {}}])
        end
      end

      context "when the product is already priced" do
        before do
          create(:contract_rate_card, organization:, contract:, rate_card: create(:rate_card, organization:, currency: "EUR", product: rate_card.product))
        end

        it "rejects the card" do
          expect { subject }.not_to change(ContractRateCard, :count)
          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:details]).to eq([{field: "rate_card", code: "product_already_priced", meta: {}}])
        end
      end
    end

    context "when the contract is pending and a start_date is given" do
      let(:contract) { create(:contract, :pending, organization:, customer:, started_at: Time.utc(2026, 12, 1)) }
      let(:create_params) { super().merge(start_date: "2026-12-15") }

      around { |example| travel_to(Time.utc(2026, 11, 10)) { example.run } }

      it "starts the card on it" do
        subject

        expect(response).to have_http_status(:ok)
        expect(json[:applied_rate_card]).to include(effective_date: "2026-12-15")
      end
    end

    context "when the contract is terminated" do
      let(:contract) { create(:contract, :terminated, organization:, customer:) }

      it "rejects the card" do
        expect { subject }.not_to change(ContractRateCard, :count)
        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:details]).to eq([{field: "contract", code: "contract_locked", meta: {}}])
      end
    end

    context "when a terminated contract reuses the external id" do
      subject do
        post_with_token(organization, "/api/v2/contracts/#{external_id}/applied_rate_cards?contract_code=#{contract.code}", {applied_rate_card: create_params})
      end

      let!(:terminated) do
        create(:contract, :terminated, organization:, customer:, external_id: contract.external_id, started_at: 2.months.ago)
      end

      it "attaches to the contract identified by its code" do
        subject

        expect(response).to have_http_status(:success)
        expect(contract.reload.applied_rate_cards.count).to eq(1)
        expect(terminated.reload.applied_rate_cards.count).to eq(0)
      end
    end
  end

  describe "GET /api/v2/contracts/:external_id/applied_rate_cards" do
    subject { get_with_token(organization, "/api/v2/contracts/#{external_id}/applied_rate_cards") }

    let(:external_id) { contract.external_id }
    let!(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, next_billing_at: first_billing_at) }
    let(:second_card) { create(:contract_rate_card, organization:, contract:, effective_date: 2.days.ago.to_date, next_billing_at: second_billing_at) }
    let(:first_billing_at) { Time.zone.parse("2026-11-10 12:00:00") }
    let(:second_billing_at) { Time.zone.parse("2026-11-11 12:00:00") }
    let(:priced_cards) do
      Array.new(3) do |index|
        product = create(:product, organization:)
        # Filtered, so the list must preload the filters as well as the products.
        card = create(:rate_card, organization:, product:, product_filter: create(:product_filter, organization:, product:))
        create(:rate_card_rate, organization:, rate_card: card)
        create(:contract_rate_card, organization:, contract:, rate_card: card,
          effective_date: (index + 1).months.ago.to_date, next_billing_at: first_billing_at)
      end
    end

    before { create(:contract_rate_card, organization:) }

    include_examples "requires API permission", "contract_rate_card", "read"

    it "returns the contract's applied rate cards" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:applied_rate_cards].map { it[:lago_id] }).to eq([contract_rate_card.id])
      expect(json[:applied_rate_cards].sole.keys).to eq(flat_keys)
      expect(json[:meta]).to eq(next_cursor: nil, prev_cursor: nil)
    end

    context "with a default card and two filtered cards of one product" do
      let(:product) { create(:product, organization:, code: "api") }
      let(:default_rate_card) { create(:rate_card, organization:, product:, currency: "EUR") }
      let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card: default_rate_card) }

      before do
        %w[eu us].each do |filter_code|
          product_filter = create(:product_filter, organization:, product:, code: filter_code)
          rate_card = create(:rate_card, organization:, product:, product_filter:, currency: "EUR")
          create(:contract_rate_card, organization:, contract:, rate_card:)
        end
      end

      it "tells the cards apart by their product and filter" do
        subject

        expect(json[:applied_rate_cards].map { [it[:product_code], it[:product_filter_code]] })
          .to match_array([["api", nil], ["api", "eu"], ["api", "us"]])
      end
    end

    it "reads stored cursors and loads only units history in one query" do
      second_card
      queries = []
      subscriber = ->(*, payload) { queries << payload[:sql] if payload[:sql].include?('FROM "billing_operations"') }

      ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") { subject }

      expect(queries.size).to eq(1)
      expect(queries.sole).to include('"billing_operations"."reason" =')
      expect(queries.sole).to include('"billing_operations"."units"')
      expect(json[:applied_rate_cards].to_h { [it[:lago_id], it[:next_billing_at]] }).to eq(
        contract_rate_card.id => first_billing_at.iso8601(6),
        second_card.id => second_billing_at.iso8601(6)
      )
    end

    it "renders stored cursors without loading each card's schedule" do
      priced_cards
      queries = Hash.new { |hash, key| hash[key] = [] }
      tables = %w[customers billing_entities rate_cards rate_card_rates rate_phases products product_filters billable_metrics]
      subscriber = lambda do |*, payload|
        sql = payload[:sql]
        tables.each { |table| queries[table] << sql if sql.include?(%(FROM "#{table}")) }
      end

      ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") { subject }

      clocks = json[:applied_rate_cards].to_h { [it[:lago_id], it[:next_billing_at]] }
      expect(clocks.slice(*priced_cards.map(&:id)).values).to all(be_present)
      expect(queries.values.flatten).not_to be_empty
      expect(queries.values.map(&:size)).to all(be <= 1)
    end

    context "with include_total_count" do
      subject { get_with_token(organization, "/api/v2/contracts/#{external_id}/applied_rate_cards", {include_total_count: true}) }

      before do
        create(:contract_rate_card, organization:, contract:)
        create(:contract_rate_card, organization:, contract:, deleted_at: Time.current)
      end

      it "counts the kept rate cards of the contract" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:meta]).to eq(next_cursor: nil, prev_cursor: nil, total_count: 2)
      end
    end

    context "with expands[]=rate_phases" do
      subject { get_with_token(organization, "/api/v2/contracts/#{external_id}/applied_rate_cards", {expands: %w[rate_phases]}) }

      it "refuses it, as only show expands" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:code]).to eq("expand_not_supported")
        expect(json[:details]).to eq([{code: "action_not_expandable", field: "expands", meta: {invalid_values: %w[rate_phases]}}])
      end
    end

    context "with an invalid limit and an unknown contract" do
      subject { get_with_token(organization, "/api/v2/contracts/unknown/applied_rate_cards", {limit: 0}) }

      it "rejects the pagination parameters first" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:code]).to eq("invalid_pagination_limit")
      end
    end

    it_behaves_like "a cursor paginated v2 endpoint", collection: :applied_rate_cards, model: ContractRateCard do
      let(:paginated_path) { "/api/v2/contracts/#{contract.external_id}/applied_rate_cards" }
      let(:create_paginated_record) { ->(created_at) { create(:contract_rate_card, organization:, contract:, created_at:) } }
      # Rendered under the same collection name, from another table.
      let(:other_table_record) { create(:plan_rate_card, organization:) }
    end

    it_behaves_like "a v2 list filtered on created_at", collection: :applied_rate_cards do
      let(:filtered_path) { "/api/v2/contracts/#{contract.external_id}/applied_rate_cards" }
      let(:create_filtered_record) { ->(created_at) { create(:contract_rate_card, organization:, contract:, created_at:) } }
    end
  end

  describe "GET /api/v2/contracts/:external_id/applied_rate_cards/:code" do
    subject { get_with_token(organization, "/api/v2/contracts/#{contract.external_id}/applied_rate_cards/#{code}") }

    let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card:) }
    let(:code) { rate_card.code }

    include_examples "requires API permission", "contract_rate_card", "read"

    it "returns the applied rate card" do
      contract_rate_card
      subject

      expect(response).to have_http_status(:success)
      expect(json[:applied_rate_card][:lago_id]).to eq(contract_rate_card.id)
      expect(json[:applied_rate_card]).to include(deleted_at: nil)
      expect(json[:applied_rate_card].keys).to eq(flat_keys)
    end

    context "when the contract is active before the card's local midnight" do
      let(:customer) { create(:customer, organization:, timezone: "Europe/Paris") }
      let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2027, 1, 9, 23)) }
      let(:rate_card) { create(:rate_card, organization:, product: create(:product, :fixed, organization:)) }
      let(:contract_rate_card) do
        create(:contract_rate_card, organization:, contract:, rate_card:, units: 8,
          billing_timezone: "America/New_York", effective_date: Date.new(2027, 1, 10))
      end

      it "returns the initial units at activation" do
        contract_rate_card
        travel_to(contract.started_at) { subject }

        expect(response).to have_http_status(:success)
        expect(json[:applied_rate_card]).to include(units: "8.0", scheduled_units: nil, scheduled_units_effective_at: nil)
      end
    end

    context "when the stored clock is blank" do
      before { contract_rate_card.update!(next_billing_at: nil) }

      it "serializes a blank clock as null" do
        contract_rate_card
        subject

        expect(response).to have_http_status(:success)
        expect(json[:applied_rate_card][:next_billing_at]).to be_nil
      end
    end

    context "with expands[]=rate_phases" do
      subject do
        get_with_token(organization, "/api/v2/contracts/#{contract.external_id}/applied_rate_cards/#{code}", {expands: %w[rate_phases]})
      end

      # Created out of position order, next to a deleted phase.
      before do
        create(:rate_phase, :contract_level, organization:, contract_rate_card:, position: 2, rate_override: create(:rate_override, organization:))
        create(:rate_phase, :contract_level, organization:, contract_rate_card:, position: 1)
        create(:rate_phase, :contract_level, organization:, contract_rate_card:, position: 3, deleted_at: Time.current)
      end

      it "embeds the phases as /rate_phases lists them" do
        subject
        expanded = json[:applied_rate_card]
        get_with_token(organization, "/api/v2/contracts/#{contract.external_id}/applied_rate_cards/#{code}/rate_phases")

        expect(json[:rate_phases].pluck(:position)).to eq([1, 2])
        expect(json[:rate_phases].second[:rate_override]).to be_present
        expect(expanded[:rate_phases]).to eq(json[:rate_phases])
        expect(expanded.keys).to eq([*flat_keys, :rate_phases])
      end
    end

    context "when the card does not exist" do
      let(:code) { "unknown" }

      it "returns a not found error" do
        subject
        expect(response).to be_v2_not_found_error("applied_rate_card")
      end
    end
  end

  describe "PUT /api/v2/contracts/:external_id/applied_rate_cards/:code" do
    subject { put_with_token(organization, "/api/v2/contracts/#{contract.external_id}/applied_rate_cards/#{rate_card.code}", {applied_rate_card: update_params}) }

    let(:update_params) { {units: "42", billing_scope: "segment"} }
    let!(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card:, units: 1) }

    include_examples "requires API permission", "contract_rate_card", "write"

    it "updates the units and billing scope" do
      subject

      expect(response).to have_http_status(:success)
      expect(contract_rate_card.reload.terms.sole.units).to eq(42)
      expect(contract_rate_card.billing_scope).to eq("segment")
      expect(json[:applied_rate_card][:billing_scope]).to eq("segment")
    end

    context "with an explicitly null billing scope" do
      let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card:, units: 1, billing_scope: "segment") }
      let(:update_params) { {billing_scope: nil, units: "42"} }

      it "keeps segment billing and updates the supplied units" do
        subject

        expect(response).to have_http_status(:ok)
        expect(json[:applied_rate_card][:billing_scope]).to eq("segment")
        expect(contract_rate_card.reload.billing_scope).to eq("segment")
        expect(contract_rate_card.terms.sole.units).to eq(42)
      end
    end

    context "when scheduling an active contract's units change" do
      subject do
        put_with_token(organization, "/api/v2/contracts/#{contract.external_id}/applied_rate_cards/#{rate_card.code}",
          {applied_rate_card: {units: "5", apply_units: application_timing}})
      end

      let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 9, 1)) }
      let(:rate_card) { create(:rate_card, organization:, product: create(:product, :fixed, organization:), currency: "EUR") }
      let(:contract_rate_card) do
        create(:contract_rate_card, organization:, contract:, rate_card:, units: 8,
          effective_date: Date.new(2026, 9, 1), billing_anchor_date: Date.new(2026, 9, 1))
      end

      let(:application_timing) { "next_billing_cycle" }
      let(:rate_effective_from) { Time.utc(2026, 9, 1) }

      around { |example| travel_to(Time.utc(2026, 9, 15)) { example.run } }

      before { create(:rate_card_rate, organization:, rate_card:, effective_from: rate_effective_from) }

      it "returns both the current and scheduled quantities" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:applied_rate_card]).to eq(
          lago_id: contract_rate_card.id,
          external_contract_id: contract.external_id,
          rate_card_code: rate_card.code,
          product_code: rate_card.product.code,
          product_filter_code: rate_card.product_filter&.code,
          units: "8.0",
          scheduled_units: "5.0",
          scheduled_units_effective_at: "2026-10-01T00:00:00.000000Z",
          billing_scope: "cycle",
          effective_date: "2026-09-01",
          billing_anchor_date: "2026-09-01",
          next_billing_at: contract_rate_card.reload.next_billing_at.iso8601(6),
          created_at: contract_rate_card.created_at.iso8601(6),
          updated_at: contract_rate_card.updated_at.iso8601(6),
          deleted_at: nil
        )
      end

      context "when applying now before the first price takes effect" do
        let(:application_timing) { "now" }
        let(:rate_effective_from) { Time.utc(2026, 9, 20) }

        it "returns a validation error instead of a server error" do
          subject

          expect(response).to have_http_status(:unprocessable_entity)
          expect(json[:details]).to eq([{code: "no_effective_rate", field: "units", meta: {}}])
          expect(contract_rate_card.reload.units_changes).to be_empty
          expect(contract_rate_card.terms.sole.units).to eq(8)
        end
      end
    end
  end

  describe "DELETE /api/v2/contracts/:external_id/applied_rate_cards/:code" do
    subject { delete_with_token(organization, "/api/v2/contracts/#{contract.external_id}/applied_rate_cards/#{rate_card.code}") }

    let!(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card:) }

    include_examples "requires API permission", "contract_rate_card", "write"

    it "discards the applied rate card" do
      subject

      expect(response).to have_http_status(:success)
      expect(contract_rate_card.reload.discarded?).to be(true)
      expect(json[:applied_rate_card][:deleted_at]).to eq(contract_rate_card.deleted_at.iso8601(6))
    end

    context "when a contract credit allocation names the rate card's product" do
      let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:) }

      before do
        organization.enable_feature_flag!(:catalog_wallets)
        create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: wallet, product: rate_card.product)
      end

      it "refuses the removal and keeps the applied rate card" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:details]).to eq([{code: "attached_to_credit_allocations", field: "rate_card", meta: {}}])
        expect(contract_rate_card.reload).not_to be_discarded
      end
    end
  end
end
