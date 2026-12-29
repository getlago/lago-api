# frozen_string_literal: true

require "rails_helper"

RSpec.describe Api::V2::Contracts::UsageController do
  describe "GET /api/v2/contracts/:external_id/current_usage", :bullet do
    subject { get_with_token(organization, "/api/v2/contracts/#{external_id}/current_usage", params) }

    let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }
    let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "EUR") }
    let(:contract) { create(:contract, organization:, customer:, started_at: Time.zone.parse("2027-01-01")) }
    let(:external_id) { contract.external_id }
    let(:params) { {} }
    let(:billing_scope) { "cycle" }
    let(:first_rate_at) { Time.utc(2027, 1, 1) }
    let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: :count_agg) }
    let(:product_category) { create(:product_category, organization:) }
    let(:metered_product) { create(:product, organization:, billable_metric:, product_category:) }
    let(:metered_rate_card) { create(:rate_card, organization:, product: metered_product, currency: "EUR") }
    let(:fixed_rate_card) do
      create(:rate_card, organization:, product: create(:product, :fixed, :standalone, organization:), currency: "EUR")
    end
    let(:rate_card_entries) { json[:current_usage][:rate_cards].index_by { |entry| entry[:rate_card_code] } }

    let(:usage_at) { Time.zone.parse("2027-02-10 12:00:00") }

    around { |example| travel_to(usage_at) { example.run } }

    before do
      [[metered_rate_card, nil, "2"], [fixed_rate_card, 3, "10"]].each do |rate_card, units, amount|
        create(:contract_rate_card, organization:, contract:, rate_card:, units:,
          effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1), billing_scope:)
        create(:rate_card_rate, organization:, rate_card:, effective_from: first_rate_at,
          rate_properties: {"amount" => amount})
      end
      create(:event, organization:, customer:, external_subscription_id: contract.external_id,
        code: billable_metric.code, timestamp: Time.zone.parse("2027-02-05"))
    end

    include_examples "requires API permission", "customer_usage", "read"

    it "returns each card on its open window" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:current_usage].except(:rate_cards)).to eq(
        external_contract_id: contract.external_id,
        external_customer_id: customer.external_id,
        currency: "EUR",
        amount_cents: 3200,
        taxes_amount_cents: 0,
        total_amount_cents: 3200
      )
      expect(rate_card_entries[metered_rate_card.code]).to eq(
        rate_card_code: metered_rate_card.code,
        rate_card_name: metered_rate_card.name,
        product_code: metered_product.code,
        product_name: metered_product.name,
        product_category_code: product_category.code,
        product_category_name: product_category.name,
        product_filter_code: nil,
        product_filter_name: nil,
        invoice_display_name: metered_product.name,
        product_type: "metered",
        billable_metric_code: billable_metric.code,
        billing_timing: "arrears",
        from_datetime: "2027-02-01T00:00:00.000000Z",
        to_datetime: "2027-02-28T23:59:59.999999Z",
        rate_phase_code: nil,
        rate_phase_name: nil,
        rate_source: "rate",
        units: "1.0",
        events_count: 1,
        amount_cents: 200,
        segments: [
          {from_datetime: "2027-02-01T00:00:00.000000Z", to_datetime: "2027-02-28T23:59:59.999999Z", rate_model: "standard",
           rate_properties: {amount: "2"}, units: "1.0", events_count: 1, amount_cents: 200}
        ]
      )
      expect(rate_card_entries[fixed_rate_card.code]).to eq(
        rate_card_code: fixed_rate_card.code,
        rate_card_name: fixed_rate_card.name,
        product_code: fixed_rate_card.product.code,
        product_name: fixed_rate_card.product.name,
        product_category_code: nil,
        product_category_name: nil,
        product_filter_code: nil,
        product_filter_name: nil,
        invoice_display_name: fixed_rate_card.product.name,
        product_type: "fixed",
        billable_metric_code: nil,
        billing_timing: "arrears",
        from_datetime: "2027-02-01T00:00:00.000000Z",
        to_datetime: "2027-02-28T23:59:59.999999Z",
        rate_phase_code: nil,
        rate_phase_name: nil,
        rate_source: "rate",
        units: "3.0",
        events_count: 0,
        amount_cents: 3000,
        segments: [
          {from_datetime: "2027-02-01T00:00:00.000000Z", to_datetime: "2027-02-28T23:59:59.999999Z", rate_model: "standard",
           rate_properties: {amount: "10"}, units: "3.0", events_count: 0, amount_cents: 3000}
        ]
      )
    end

    context "with a midcycle rate change" do
      let(:params) { {apply_taxes: false} }

      before do
        create(:rate_card_rate, organization:, rate_card: metered_rate_card, effective_from: Time.zone.parse("2027-02-07"),
          rate_properties: {"amount" => "5"})
        create(:event, organization:, customer:, external_subscription_id: contract.external_id,
          code: billable_metric.code, timestamp: Time.zone.parse("2027-02-08"))
      end

      shared_examples "returns the selected obligation" do
        it "returns its complete window and summed usage, and each segment with its own rate" do
          subject

          expect(response).to have_http_status(:success)
          expect(rate_card_entries[metered_rate_card.code]).to eq(
            rate_card_code: metered_rate_card.code,
            rate_card_name: metered_rate_card.name,
            product_code: metered_product.code,
            product_name: metered_product.name,
            product_category_code: product_category.code,
            product_category_name: product_category.name,
            product_filter_code: nil,
            product_filter_name: nil,
            invoice_display_name: metered_product.name,
            product_type: "metered",
            billable_metric_code: billable_metric.code,
            billing_timing: "arrears",
            from_datetime: expected_start,
            to_datetime: "2027-02-28T23:59:59.999999Z",
            rate_phase_code: nil,
            rate_phase_name: nil,
            rate_source: "rate",
            units: expected_units,
            events_count: expected_events,
            amount_cents: expected_amount,
            segments: expected_segments
          )
        end
      end

      context "with cycle scope" do
        let(:expected_start) { "2027-02-01T00:00:00.000000Z" }
        let(:expected_units) { "2.0" }
        let(:expected_events) { 2 }
        let(:expected_amount) { 700 } # One event at 2 EUR and one at 5 EUR.
        let(:expected_segments) do
          [
            {from_datetime: "2027-02-01T00:00:00.000000Z", to_datetime: "2027-02-06T23:59:59.999999Z", rate_model: "standard",
             rate_properties: {amount: "2"}, units: "1.0", events_count: 1, amount_cents: 200},
            {from_datetime: "2027-02-07T00:00:00.000000Z", to_datetime: "2027-02-28T23:59:59.999999Z", rate_model: "standard",
             rate_properties: {amount: "5"}, units: "1.0", events_count: 1, amount_cents: 500}
          ]
        end

        include_examples "returns the selected obligation"
      end

      context "with segment scope" do
        let(:billing_scope) { "segment" }
        let(:expected_start) { "2027-02-07T00:00:00.000000Z" }
        let(:expected_units) { "1.0" }
        let(:expected_events) { 1 }
        let(:expected_amount) { 500 }
        let(:expected_segments) do
          [
            {from_datetime: "2027-02-07T00:00:00.000000Z", to_datetime: "2027-02-28T23:59:59.999999Z", rate_model: "standard",
             rate_properties: {amount: "5"}, units: "1.0", events_count: 1, amount_cents: 500}
          ]
        end

        include_examples "returns the selected obligation"
      end
    end

    context "when a future volume rate takes effect during the cycle" do
      let(:params) { {apply_taxes: false} }

      before do
        create(:rate_card_rate, organization:, rate_card: metered_rate_card, effective_from: Time.utc(2027, 2, 7),
          rate_model: :volume, rate_properties: {volume_ranges: [
            {from_value: 0, to_value: 1, per_unit_amount: "5", flat_amount: "0"},
            {from_value: 1, to_value: nil, per_unit_amount: "3", flat_amount: "1"}
          ]})
        create(:event, organization:, customer:, external_subscription_id: contract.external_id,
          code: billable_metric.code, timestamp: Time.utc(2027, 2, 7))
      end

      it "counts the switch event once and selects the volume tier from both segments" do
        subject
        expect(rate_card_entries.fetch(metered_rate_card.code).fetch(:segments).pluck(:units, :events_count, :amount_cents))
          .to eq([["1.0", 1, 200], ["1.0", 1, 400]]) # R2: one event at €3 + €1 flat.
      end

      context "when the first rate starts after the cycle begins" do
        let(:first_rate_at) { Time.utc(2027, 2, 5) }

        before do
          create(:event, organization:, customer:, external_subscription_id: contract.external_id,
            code: billable_metric.code, timestamp: first_rate_at - 1.second)
        end

        it "reports coverage from the first priced event boundary and carries only priced events into volume" do
          subject

          card = rate_card_entries.fetch(metered_rate_card.code)
          expect(card.fetch(:from_datetime)).to eq(first_rate_at.iso8601(6))
          expect(card.fetch(:segments).pluck(:events_count, :units, :amount_cents))
            .to eq([[1, "1.0", 200], [1, "1.0", 400]]) # One €2 event, then one €3 event plus €1 flat.
        end
      end

      context "with segment scope" do
        let(:billing_scope) { "segment" }

        it "starts the volume tiers over" do
          subject
          expect(rate_card_entries.fetch(metered_rate_card.code).fetch(:segments).pluck(:units, :events_count, :amount_cents))
            .to eq([["1.0", 1, 500]])
        end
      end
    end

    context "when regional pricing starts in the third week of a cycle" do
      let(:usage_at) { Time.utc(2027, 2, 28, 12) }
      let(:params) { {apply_taxes: false} }

      before do
        create(:rate_card_rate, organization:, rate_card: metered_rate_card, effective_from: Time.utc(2027, 2, 8),
          rate_properties: {amount: "3"})
        create(:rate_card_rate, organization:, rate_card: metered_rate_card, effective_from: Time.utc(2027, 2, 15),
          rate_model: :graduated, rate_properties: {pricing_group_keys: ["region"], graduated_ranges: [
            {from_value: 0, to_value: 1, per_unit_amount: "4", flat_amount: "0"},
            {from_value: 1, to_value: nil, per_unit_amount: "1", flat_amount: "0"}
          ]})
        create(:rate_card_rate, organization:, rate_card: metered_rate_card, effective_from: Time.utc(2027, 2, 22),
          rate_model: :volume, rate_properties: {pricing_group_keys: ["region"], volume_ranges: [
            {from_value: 0, to_value: 1, per_unit_amount: "6", flat_amount: "0"},
            {from_value: 1, to_value: nil, per_unit_amount: "2", flat_amount: "0"}
          ]})
        [8, 15, 22].each do |day|
          create(:event, organization:, customer:, external_subscription_id: contract.external_id,
            code: billable_metric.code, timestamp: Time.utc(2027, 2, day), properties: {region: "eu"})
        end
      end

      it "starts the regional balance at zero and uses it at the next model switch" do
        subject

        # Week three prices its first EU unit at €4; week four closes at two EU units and bills one at €2.
        expect(rate_card_entries.fetch(metered_rate_card.code).fetch(:segments).pluck(:units, :amount_cents))
          .to eq([["1.0", 200], ["1.0", 300], ["1.0", 400], ["1.0", 200]])
      end
    end

    context "with an intro phase overriding the rate" do
      before do
        contract_rate_card = contract.applied_rate_cards.find_by!(rate_card: metered_rate_card)
        create(:rate_phase, :contract_level, organization:, contract_rate_card:, plan_rate_card: nil, code: "intro",
          name: "Intro", position: 1, billing_interval_cycle_count: 2,
          rate_override: create(:rate_override, organization:, rate_model: "package",
            rate_properties: {"amount" => "1", "package_size" => 1, "free_units" => 0}))
      end

      it "returns the phase's rate" do
        subject

        expect(rate_card_entries[metered_rate_card.code]).to include(
          rate_phase_code: "intro", rate_phase_name: "Intro", rate_source: "phase_override", amount_cents: 100
        )
        expect(rate_card_entries[metered_rate_card.code][:segments].sole).to include(
          rate_model: "package", rate_properties: {amount: "1", package_size: 1, free_units: 0}, amount_cents: 100
        )
      end
    end

    context "with a product type filter" do
      let(:params) { {product_type: "fixed"} }

      it "returns the matching cards and their totals only" do
        subject

        expect(json[:current_usage][:rate_cards].map { |entry| entry[:rate_card_code] }).to eq([fixed_rate_card.code])
        expect(json[:current_usage]).to include(amount_cents: 3000, total_amount_cents: 3000)
      end
    end

    context "with a card scoped to a product filter" do
      let(:eu_filter) do
        create(:product_filter, organization:, product: metered_product, name: "EU region", invoice_display_name: "API calls (EU)")
      end
      let(:eu_rate_card) do
        create(:rate_card, organization:, product: metered_product, product_filter: eu_filter, currency: "EUR")
      end
      let(:params) { {product_filter_code: eu_filter.code} }

      before do
        region = create(:billable_metric_filter, organization:, billable_metric:, key: "region", values: %w[eu us])
        create(:product_filter_value, organization:, product_filter: eu_filter, billable_metric_filter: region, value: "eu")
        create(:contract_rate_card, organization:, contract:, rate_card: eu_rate_card,
          effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1))
        create(:rate_card_rate, organization:, rate_card: eu_rate_card, effective_from: Time.zone.parse("2027-01-01"),
          rate_properties: {"amount" => "2"})
        create(:event, organization:, customer:, external_subscription_id: contract.external_id,
          code: billable_metric.code, timestamp: Time.zone.parse("2027-02-06"), properties: {region: "eu"})
      end

      it "returns the filter's card with the filter's names" do
        subject

        expect(json[:current_usage][:rate_cards].sole).to include(
          rate_card_code: eu_rate_card.code, product_code: metered_product.code,
          product_filter_code: eu_filter.code, product_filter_name: "EU region", invoice_display_name: "API calls (EU)",
          units: "1.0", amount_cents: 200
        )
      end
    end

    context "with an unknown product type" do
      let(:params) { {product_type: "usage"} }

      it "returns a validation error" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:details]).to eq([{code: "value_is_invalid", field: "product_type", meta: {allowed_values: %w[metered fixed]}}])
      end
    end

    context "with taxes" do
      before do
        create(:customer_applied_tax, customer:, tax: create(:tax, organization:, rate: 20))
      end

      it "applies them" do
        subject

        expect(json[:current_usage]).to include(amount_cents: 3200, taxes_amount_cents: 640, total_amount_cents: 3840)
      end

      context "when apply_taxes is false" do
        let(:params) { {apply_taxes: "false"} }

        it "leaves them out" do
          subject

          expect(json[:current_usage]).to include(taxes_amount_cents: 0, total_amount_cents: 3200)
        end
      end
    end

    # The error renders no entry, so the eager loading the entries need goes unused.
    context "when the customer's tax provider cannot resolve the taxes", bullet: {n_plus_one_query: true, unused_eager_loading: false} do
      let(:integration) { create(:anrok_integration, organization:) }

      before do
        create(:anrok_customer, integration:, customer:)
        stub_request(:post, "https://api.nango.dev/action/trigger")
          .to_return(body: File.read(Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/failure_response.json")))
      end

      it "answers with a provider error naming the provider, without its message" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "provider_error", details: [{code: "provider_error", field: "base", meta: {provider_name: "anrok"}}])
      end
    end

    # As above, the error renders no entry, so the eager loading the entries need goes unused.
    context "when the customer's tax provider throttles the request", bullet: {n_plus_one_query: true, unused_eager_loading: false} do
      let(:integration) { create(:anrok_integration, organization:) }

      before do
        create(:anrok_customer, integration:, customer:)
        allow(Throttling).to receive(:for).with(:anrok).and_return(instance_double(Throttling::Base, check: false))
      end

      it "answers with a too many provider requests error naming the provider, without its message" do
        subject

        expect(response).to have_http_status(:too_many_requests)
        expect(json).to eq(
          code: "too_many_provider_requests",
          details: [{code: "too_many_provider_requests", field: "base", meta: {provider_name: "anrok"}}]
        )
      end
    end

    # As above, the error renders no entry, so the eager loading the entries need goes unused.
    context "when the customer's tax provider fails with a transient error", bullet: {n_plus_one_query: true, unused_eager_loading: false} do
      let(:integration) { create(:anrok_integration, organization:) }

      before do
        create(:anrok_customer, integration:, customer:)
        stub_request(:post, "https://api.nango.dev/action/trigger").to_return(status: 502, body: "")
      end

      it "answers with a provider error naming the provider" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "provider_error", details: [{code: "provider_error", field: "base", meta: {provider_name: "anrok"}}])
      end
    end

    context "when the request limit of the customer's tax provider is reached", bullet: {n_plus_one_query: true, unused_eager_loading: false} do
      let(:integration) { create(:anrok_integration, organization:) }

      before do
        create(:anrok_customer, integration:, customer:)
        stub_request(:post, "https://api.nango.dev/action/trigger")
          .to_return(status: 429, body: {error: {code: "SSS_REQUEST_LIMIT_EXCEEDED"}}.to_json)
      end

      it "answers with a too many provider requests error naming the provider" do
        subject

        expect(response).to have_http_status(:too_many_requests)
        expect(json).to eq(
          code: "too_many_provider_requests",
          details: [{code: "too_many_provider_requests", field: "base", meta: {provider_name: "anrok"}}]
        )
      end
    end

    context "with a Fonoa customer" do
      let(:integration) { create(:fonoa_integration, organization:) }
      let(:calculations_url) { "https://api-demo.fonoa.com/tax/v2/calculations" }

      before do
        create(:fonoa_customer, integration:, customer:)
        create(:fonoa_collection_mapping, integration:, mapping_type: :fallback_item, settings: {external_id: "fs_0504020000", external_name: "SaaS"})
        stub_request(:post, calculations_url).to_return(status: 200, headers: {"Content-Type" => "application/json"}, body: lambda { |request|
          # Fonoa taxes each line at 20 %.
          sent = JSON.parse(request.body, decimal_class: BigDecimal)["transaction"]["items"]
          items = sent.map do |item|
            tax = format("%.2f", item["unit_price"] * BigDecimal("0.2"))
            {id: item["id"], indirect_tax_amount: tax, tax_breakdown: [{name: "VAT", rate: "0.2", amount: tax, type: "vat"}]}
          end
          total_net = format("%.2f", sent.sum { it["unit_price"] })
          total_tax = format("%.2f", items.sum { BigDecimal(it[:indirect_tax_amount]) })
          {data: {result: {total_net:, total_taxes: [{type: "indirect", tax_type: "VAT", amount: total_tax}], items:}}}.to_json
        })
      end

      it "applies the Fonoa taxes of the contract usage" do
        subject

        expect(response).to have_http_status(:success)
        # 20 % of the metered card (200) and of the fixed card (3000).
        expect(json[:current_usage]).to include(amount_cents: 3200, taxes_amount_cents: 40 + 600, total_amount_cents: 3840)
        expect(WebMock).to have_requested(:post, calculations_url).with { |request|
          transaction = JSON.parse(request.body)["transaction"]
          !transaction.key?("id") &&
            transaction["date"] == "2027-02-10T00:00:00+00:00" &&
            transaction["description"] == "lago_contract_usage:#{contract.external_id}"
        }.once
      end

      # The error renders no entry, so the eager loading the entries need goes unused.
      context "when Fonoa throttles the request", bullet: {n_plus_one_query: true, unused_eager_loading: false} do
        before { stub_request(:post, calculations_url).to_return(status: 429, body: "") }

        it "answers with a too many provider requests error naming Fonoa" do
          subject

          expect(response).to have_http_status(:too_many_requests)
          expect(json).to eq(
            code: "too_many_provider_requests",
            details: [{code: "too_many_provider_requests", field: "base", meta: {provider_name: "fonoa"}}]
          )
        end
      end

      context "when Fonoa is down", bullet: {n_plus_one_query: true, unused_eager_loading: false} do
        before { stub_request(:post, calculations_url).to_return(status: 503, body: "") }

        it "answers with a provider error naming Fonoa" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(code: "provider_error", details: [{code: "provider_error", field: "base", meta: {provider_name: "fonoa"}}])
        end
      end
    end

    context "with a pending replacement" do
      let(:params) { {contract_code: contract.code} }

      before do
        create(:contract, :pending, organization:, customer:, external_id: contract.external_id)
      end

      it "returns the usage of the contract identified by its code" do
        subject

        expect(json[:current_usage][:rate_cards].size).to eq(2)
      end
    end

    context "when the contract is pending" do
      let(:contract) { create(:contract, :pending, organization:, customer:) }

      it "returns no usage" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:current_usage]).to include(rate_cards: [], amount_cents: 0, total_amount_cents: 0)
      end
    end

    context "when the contract is terminated" do
      let(:contract) do
        create(:contract, :terminated, organization:, customer:, started_at: Time.zone.parse("2027-01-01"),
          ended_at: Time.zone.parse("2027-02-01"))
      end

      it "returns no usage" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:current_usage]).to include(rate_cards: [], amount_cents: 0, total_amount_cents: 0)
      end
    end

    context "when the selected contract was canceled after its start date" do
      let(:contract) do
        create(:contract, :canceled, organization:, customer:, started_at: Time.zone.parse("2027-01-01"),
          canceled_at: Time.zone.parse("2027-02-01"))
      end
      let(:params) { {contract_code: contract.code} }

      before { create(:contract, organization:, customer:, external_id: contract.external_id) }

      it "returns no usage from the shared external id" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:current_usage]).to include(rate_cards: [], amount_cents: 0, taxes_amount_cents: 0, total_amount_cents: 0)
      end
    end

    context "with an unknown external id" do
      let(:external_id) { "unknown" }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("contract")
      end
    end

    context "with a contract of another organization" do
      let(:customer) { create(:customer, timezone: "UTC", currency: "EUR") }
      let(:contract) do
        create(:contract, organization: customer.organization, customer:, started_at: Time.zone.parse("2027-01-01"))
      end

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("contract")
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

    context "with the product usage buckets", clickhouse: {clean_before: true} do
      # Product A is served from its bucket. Product B gained a filter after its segment opened, so
      # the pipeline may have matched its events under other filters: it reads its events.
      include_context "with realtime usage availability"

      let(:organization) do
        create(:organization, :serving_realtime_usage, clickhouse_events_store: true, feature_flags: %w[product_catalog realtime_usage])
      end
      let(:params) { {apply_taxes: false} }
      let(:other_metric) { create(:billable_metric, organization:, aggregation_type: :count_agg) }
      let(:other_product) { create(:product, :metered, organization:, billable_metric: other_metric) }
      let(:other_rate_card) { create(:rate_card, organization:, product: other_product, currency: "EUR") }

      def write_bucket(product, units)
        create(:clickhouse_product_usage_bucket, contract:, product:, aggregation_type: "count",
          bucket: Time.zone.parse("2027-02-05"), last_event_at: Time.zone.parse("2027-02-05"),
          units:, events_count: units.to_i)
      end

      def send_product_event(metric)
        create(:clickhouse_product_events_enriched, organization:, external_contract_id: contract.external_id,
          code: metric.code, timestamp: Time.zone.parse("2027-02-05"), properties: {}, value: "1")
      end

      before do
        ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = "product_events_raw"
        create(:contract_rate_card, organization:, contract:, rate_card: other_rate_card,
          effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1), billing_scope:)
        create(:rate_card_rate, organization:, rate_card: other_rate_card, effective_from: Time.zone.parse("2027-01-01"),
          rate_properties: {"amount" => "3"})

        # Everything set up before the segments opened on Feb 1, but B's filter, created now.
        opened_before = Time.zone.parse("2027-01-15")
        [billable_metric, other_metric, metered_product, other_product].each { it.update_columns(updated_at: opened_before) } # rubocop:disable Rails/SkipsModelValidations
        contract.applied_rate_cards.update_all(created_at: opened_before) # rubocop:disable Rails/SkipsModelValidations
        create(:product_filter, :with_values, organization:, product: other_product)

        # One event per product: the buckets hold more, so the source of each answer shows.
        [billable_metric, other_metric].each { send_product_event(it) }
        write_bucket(metered_product, "5.0")
        write_bucket(other_product, "9.0")
        allow(Yabeda.realtime_usage.contract_usage_duration).to receive(:measure)
      end

      after { ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = nil }

      it "serves each segment from the buckets or from its events" do
        subject

        expect(response).to have_http_status(:success)
        expect(rate_card_entries[metered_rate_card.code]).to include(units: "5.0", events_count: 5, amount_cents: 1000) # bucket, 5 at 2 EUR
        expect(rate_card_entries[other_rate_card.code]).to include(units: "1.0", events_count: 1, amount_cents: 300) # event, 1 at 3 EUR
        expect(Yabeda.realtime_usage.contract_usage_duration).to have_received(:measure).with({caller: "rest", path: "mixed"}, anything)
      end
    end
  end
end
