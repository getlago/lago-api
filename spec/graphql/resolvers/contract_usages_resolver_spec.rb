# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::ContractUsagesResolver do
  around { |example| travel_to(Time.zone.parse("2027-02-10 12:00:00")) { example.run } }

  let_it_be(:organization, refind: true) { create_default(:organization, feature_flags: [:product_catalog]) }
  let_it_be(:membership, refind: true) { create_default(:membership) }
  let(:required_permission) { "contracts:view" }
  let(:query) do
    <<~GQL
      query($contractId: ID!, $withoutProductCategory: Boolean) {
        contractUsages(contractId: $contractId, withoutProductCategory: $withoutProductCategory) {
          collection { rateCardCode productName units amountCents }
          metadata { currentPage totalCount }
        }
      }
    GQL
  end
  let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "EUR") }
  let(:contract) { create(:contract, organization:, customer:, started_at: Time.zone.parse("2027-01-01")) }
  let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: :count_agg) }
  let(:product) { create(:product, :standalone, :metered, organization:, billable_metric:) }
  let(:rate_card) { create(:rate_card, organization:, product:, billing_timing: :arrears, currency: "EUR") }
  let(:billing_scope) { "cycle" }
  let(:contract_rate_card) do
    create(:contract_rate_card, organization:, contract:, rate_card:,
      effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1), billing_scope:)
  end
  let(:rate) do
    create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2027-01-01"),
      rate_properties: {"amount" => "2"})
  end

  # A second, differently-scoped card - referenced only by tests that need to prove a filter
  # argument actually reaches the service and excludes it, not just that the matching card appears.
  let(:categorized_product) { create(:product, organization:, billable_metric: create(:billable_metric, organization:)) }
  let(:categorized_rate_card) { create(:rate_card, organization:, product: categorized_product, currency: "EUR") }
  let(:categorized_contract_rate_card) do
    create(:contract_rate_card, organization:, contract:, rate_card: categorized_rate_card,
      effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1))
  end

  def create_excluded_card
    categorized_contract_rate_card
    create(:rate_card_rate, organization:, rate_card: categorized_rate_card,
      effective_from: Time.zone.parse("2027-01-01"), rate_properties: {"amount" => "9"})
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:view"

  context "with a recurring sum across a rate change" do
    let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: :sum_agg, field_name: "quantity", recurring: true) }
    let(:query) do
      <<~GQL
        query($contractId: ID!) {
          contractUsages(contractId: $contractId) {
            collection { units eventsCount amountCents }
          }
        }
      GQL
    end

    before do
      contract_rate_card
      rate
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2027-02-07"),
        rate_properties: {"amount" => "5"})
      [["2027-01-10", 16], ["2027-02-05", 12], ["2027-02-08", 4]].each do |date, quantity|
        create(:event, organization:, customer:, external_subscription_id: contract.external_id,
          code: billable_metric.code, timestamp: Time.zone.parse(date), properties: {quantity:})
      end
    end

    it "returns the closing quantity and event count, but sums both segment amounts" do
      result = execute_graphql(
        current_user: membership.user, current_organization: organization,
        permissions: required_permission, query:, variables: {contractId: contract.id}
      )

      expect(result["data"]["contractUsages"]["collection"]).to eq([
        {"units" => 32.0, "eventsCount" => 3, "amountCents" => (28 * 200 + 32 * 500).to_s}
      ]) # January's 16 units plus February's 12 and 4, with the cumulative balance priced at each rate.
    end
  end

  %i[max_agg latest_agg].each do |aggregation_type|
    context "with cycle-scoped #{aggregation_type} across a rate change" do
      let(:billable_metric) { create(:billable_metric, organization:, aggregation_type:, field_name: "quantity") }
      let(:query) do
        <<~GQL
          query($contractId: ID!) {
            contractUsages(contractId: $contractId) {
              collection { reportedEventsCount: eventsCount units eventsCount amountCents }
            }
          }
        GQL
      end

      before do
        contract_rate_card
        rate
        create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2027-02-07"),
          rate_properties: {"amount" => "5"})
        [["2027-02-05", 10], ["2027-02-08", 6]].each do |date, quantity|
          create(:event, organization:, customer:, external_subscription_id: contract.external_id,
            code: billable_metric.code, timestamp: Time.zone.parse(date), properties: {quantity:})
        end

        other_metric = create(:billable_metric, organization:, aggregation_type:, field_name: "quantity")
        other_product = create(:product, :standalone, :metered, organization:, billable_metric: other_metric)
        other_card = create(:rate_card, organization:, product: other_product, billing_timing: :arrears, currency: "EUR")
        create(:contract_rate_card, organization:, contract:, rate_card: other_card,
          effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1), billing_scope:)
        create(:rate_card_rate, organization:, rate_card: other_card, effective_from: Time.zone.parse("2027-01-01"),
          rate_properties: {"amount" => "2"})
        create(:event, organization:, customer:, external_subscription_id: contract.external_id,
          code: other_metric.code, timestamp: Time.zone.parse("2027-02-08"), properties: {quantity: 3})

        allow(BillingSegments::CompatibleRuns).to receive(:closing_segments_at).and_call_original
      end

      it "reduces the reported quantities once per card and prices at the closing rate" do
        result = execute_graphql(
          current_user: membership.user, current_organization: organization,
          permissions: required_permission, query:, variables: {contractId: contract.id}
        )
        units = (aggregation_type == :max_agg) ? 10 : 6

        expect(result["errors"]).to be_nil
        expect(result["data"]["contractUsages"]["collection"]).to match_array([
          {"units" => units.to_f, "reportedEventsCount" => 2, "eventsCount" => 2, "amountCents" => (units * 500).to_s},
          {"units" => 3.0, "reportedEventsCount" => 1, "eventsCount" => 1, "amountCents" => (3 * 200).to_s}
        ]) # Max retains 10; Latest decreases to 6. Only the closing EUR 5 rate applies.
        expect(BillingSegments::CompatibleRuns).to have_received(:closing_segments_at).twice
      end
    end
  end

  context "with a priced rate card" do
    before do
      contract_rate_card
      rate
      [Time.zone.parse("2027-01-10"), Time.zone.parse("2027-02-05")].each do |event_timestamp|
        create(:event, organization:, customer:, external_subscription_id: contract.external_id,
          code: billable_metric.code, timestamp: event_timestamp)
      end
    end

    it "returns the contract's rate card usage" do
      result = execute_graphql(
        current_user: membership.user, current_organization: organization,
        permissions: required_permission, query:,
        variables: {contractId: contract.id, withoutProductCategory: true}
      )

      collection = result["data"]["contractUsages"]["collection"]
      expect(collection.sole).to include("rateCardCode" => rate_card.code, "productName" => product.name, "units" => 1.0, "amountCents" => "200")
    end

    context "with a midcycle rate change" do
      let(:query) do
        <<~GQL
          query($contractId: ID!) {
            contractUsages(contractId: $contractId) {
              collection { fromDatetime toDatetime units eventsCount amountCents }
            }
          }
        GQL
      end

      before do
        create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2027-02-07"),
          rate_properties: {"amount" => "5"})
        create(:event, organization:, customer:, external_subscription_id: contract.external_id,
          code: billable_metric.code, timestamp: Time.zone.parse("2027-02-08"))
      end

      shared_examples "returns the selected obligation" do
        it "reports its complete window and summed usage" do
          result = execute_graphql(
            current_user: membership.user, current_organization: organization,
            permissions: required_permission, query:, variables: {contractId: contract.id}
          )

          expect(result["data"]["contractUsages"]["collection"].sole).to eq(
            "fromDatetime" => expected_start, "toDatetime" => "2027-02-28T23:59:59Z",
            "units" => expected_units, "eventsCount" => expected_events, "amountCents" => expected_amount
          )
        end
      end

      context "with cycle scope" do
        let(:expected_start) { "2027-02-01T00:00:00Z" }
        let(:expected_units) { 2.0 }
        let(:expected_events) { 2 }
        let(:expected_amount) { "700" } # One event at 2 EUR and one at 5 EUR.

        include_examples "returns the selected obligation"
      end

      context "with segment scope" do
        let(:billing_scope) { "segment" }
        let(:expected_start) { "2027-02-07T00:00:00Z" }
        let(:expected_units) { 1.0 }
        let(:expected_events) { 1 }
        let(:expected_amount) { "500" }

        include_examples "returns the selected obligation"
      end
    end

    it "excludes a categorized card when withoutProductCategory is true, proving the argument reaches the service" do
      create_excluded_card

      result = execute_graphql(
        current_user: membership.user, current_organization: organization,
        permissions: required_permission, query:,
        variables: {contractId: contract.id, withoutProductCategory: true}
      )

      expect(result["data"]["contractUsages"]["collection"].sole["rateCardCode"]).to eq(rate_card.code)
    end

    context "with searchTerm" do
      let(:query) do
        <<~GQL
          query($contractId: ID!, $searchTerm: String) {
            contractUsages(contractId: $contractId, searchTerm: $searchTerm) {
              collection { rateCardCode }
            }
          }
        GQL
      end

      it "matches on product name and excludes non-matching cards" do
        create_excluded_card

        result = execute_graphql(
          current_user: membership.user, current_organization: organization,
          permissions: required_permission, query:,
          variables: {contractId: contract.id, searchTerm: product.name}
        )

        expect(result["data"]["contractUsages"]["collection"].sole["rateCardCode"]).to eq(rate_card.code)
      end
    end

    context "with page beyond the available rows" do
      let(:query) do
        <<~GQL
          query($contractId: ID!, $page: Int) {
            contractUsages(contractId: $contractId, page: $page) {
              collection { rateCardCode }
              metadata { currentPage totalCount }
            }
          }
        GQL
      end

      it "returns an empty collection, not an out-of-range error" do
        result = execute_graphql(
          current_user: membership.user, current_organization: organization,
          permissions: required_permission, query:,
          variables: {contractId: contract.id, page: 5}
        )

        expect(result["data"]["contractUsages"]["collection"]).to eq([])
        expect(result["data"]["contractUsages"]["metadata"]["totalCount"]).to eq(1)
      end
    end

    context "with page 0" do
      let(:query) do
        <<~GQL
          query($contractId: ID!, $page: Int) {
            contractUsages(contractId: $contractId, page: $page) {
              collection { rateCardCode }
            }
          }
        GQL
      end

      it "returns a validation error instead of a negative-offset slice" do
        result = execute_graphql(
          current_user: membership.user, current_organization: organization,
          permissions: required_permission, query:,
          variables: {contractId: contract.id, page: 0}
        )

        expect_graphql_error(result:, message: "Unprocessable Entity")
      end
    end

    context "with a non-positive limit" do
      let(:query) do
        <<~GQL
          query($contractId: ID!, $limit: Int) {
            contractUsages(contractId: $contractId, limit: $limit) {
              collection { rateCardCode }
            }
          }
        GQL
      end

      it "returns a validation error instead of crashing" do
        result = execute_graphql(
          current_user: membership.user, current_organization: organization,
          permissions: required_permission, query:,
          variables: {contractId: contract.id, limit: 0}
        )

        expect_graphql_error(result:, message: "Unprocessable Entity")
      end
    end

    context "with withoutProductFilter (the \"Not defined\" option)" do
      let(:query) do
        <<~GQL
          query($contractId: ID!, $withoutProductFilter: Boolean) {
            contractUsages(contractId: $contractId, withoutProductFilter: $withoutProductFilter) {
              collection { rateCardCode }
            }
          }
        GQL
      end

      it "matches rate cards with no product filter, excluding a filtered one" do
        product_filter = create(:product_filter, organization:, product: categorized_product)
        filtered_rate_card = create(:rate_card, organization:, product: categorized_product, product_filter:, currency: "EUR")
        create(:contract_rate_card, organization:, contract:, rate_card: filtered_rate_card,
          effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1))
        create(:rate_card_rate, organization:, rate_card: filtered_rate_card,
          effective_from: Time.zone.parse("2027-01-01"), rate_properties: {"amount" => "9"})

        result = execute_graphql(
          current_user: membership.user, current_organization: organization,
          permissions: required_permission, query:,
          variables: {contractId: contract.id, withoutProductFilter: true}
        )

        expect(result["data"]["contractUsages"]["collection"].sole["rateCardCode"]).to eq(rate_card.code)
      end
    end

    context "with productIds" do
      let(:query) do
        <<~GQL
          query($contractId: ID!, $productIds: [ID!]) {
            contractUsages(contractId: $contractId, productIds: $productIds) {
              collection { rateCardCode }
            }
          }
        GQL
      end

      it "excludes a card on another product, proving the argument reaches the service" do
        create_excluded_card

        result = execute_graphql(
          current_user: membership.user, current_organization: organization,
          permissions: required_permission, query:,
          variables: {contractId: contract.id, productIds: [product.id]}
        )

        expect(result["data"]["contractUsages"]["collection"].sole["rateCardCode"]).to eq(rate_card.code)
      end
    end

    context "with productCategoryIds" do
      let(:query) do
        <<~GQL
          query($contractId: ID!, $productCategoryIds: [ID!]) {
            contractUsages(contractId: $contractId, productCategoryIds: $productCategoryIds) {
              collection { rateCardCode }
            }
          }
        GQL
      end

      it "matches only the requested category, excluding the standalone card" do
        create_excluded_card

        result = execute_graphql(
          current_user: membership.user, current_organization: organization,
          permissions: required_permission, query:,
          variables: {contractId: contract.id, productCategoryIds: [categorized_product.product_category_id]}
        )

        expect(result["data"]["contractUsages"]["collection"].sole["rateCardCode"]).to eq(categorized_rate_card.code)
      end
    end

    context "with productFilterIds" do
      let(:query) do
        <<~GQL
          query($contractId: ID!, $productFilterIds: [ID!]) {
            contractUsages(contractId: $contractId, productFilterIds: $productFilterIds) {
              collection { rateCardCode }
            }
          }
        GQL
      end

      it "matches only the requested product filter, excluding the unfiltered cards" do
        product_filter = create(:product_filter, organization:, product: categorized_product)
        filtered_rate_card = create(:rate_card, organization:, product: categorized_product, product_filter:, currency: "EUR")
        create(:contract_rate_card, organization:, contract:, rate_card: filtered_rate_card,
          effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1))
        create(:rate_card_rate, organization:, rate_card: filtered_rate_card,
          effective_from: Time.zone.parse("2027-01-01"), rate_properties: {"amount" => "9"})

        result = execute_graphql(
          current_user: membership.user, current_organization: organization,
          permissions: required_permission, query:,
          variables: {contractId: contract.id, productFilterIds: [product_filter.id]}
        )

        expect(result["data"]["contractUsages"]["collection"].sole["rateCardCode"]).to eq(filtered_rate_card.code)
      end
    end

    context "with productType" do
      let(:query) do
        <<~GQL
          query($contractId: ID!, $productType: ProductTypeEnum) {
            contractUsages(contractId: $contractId, productType: $productType) {
              collection { rateCardCode }
            }
          }
        GQL
      end

      it "matches only the requested product type, excluding the metered card" do
        fixed_rate_card = create(:rate_card, organization:, product: create(:product, :fixed, :standalone, organization:), currency: "EUR")
        create(:contract_rate_card, organization:, contract:, rate_card: fixed_rate_card, units: 1,
          effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1))
        create(:rate_card_rate, organization:, rate_card: fixed_rate_card,
          effective_from: Time.zone.parse("2027-01-01"), rate_properties: {"amount" => "9"})

        result = execute_graphql(
          current_user: membership.user, current_organization: organization,
          permissions: required_permission, query:,
          variables: {contractId: contract.id, productType: "fixed"}
        )

        expect(result["data"]["contractUsages"]["collection"].sole["rateCardCode"]).to eq(fixed_rate_card.code)
      end
    end
  end

  context "with a product's filter card chronologically split from its own unfiltered card by another product" do
    let(:eu_filter) { create(:product_filter, organization:, product:) }
    let(:filtered_rate_card) { create(:rate_card, organization:, product:, product_filter: eu_filter, currency: "EUR") }

    let(:query) do
      <<~GQL
        query($contractId: ID!) {
          contractUsages(contractId: $contractId) {
            collection { rateCardCode }
          }
        }
      GQL
    end

    before do
      region = create(:billable_metric_filter, organization:, billable_metric:, key: "region", values: %w[eu us])
      create(:product_filter_value, organization:, product_filter: eu_filter, billable_metric_filter: region, value: "eu")

      # Windows chronologically interleave B between A's two cards (Feb1, Feb5, Feb8) so a plain
      # chronological sort would place B between them - proving grouping, not luck, keeps them adjacent.
      contract_rate_card
      rate

      create(:contract_rate_card, organization:, contract:, rate_card: filtered_rate_card,
        effective_date: Date.new(2027, 2, 1), billing_anchor_date: Date.new(2027, 2, 1))
      create(:rate_card_rate, organization:, rate_card: filtered_rate_card, billing_interval_unit: "week",
        effective_from: Time.zone.parse("2027-02-01"), rate_properties: {"amount" => "9"})

      create(:contract_rate_card, organization:, contract:, rate_card: categorized_rate_card,
        effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1))
      create(:rate_card_rate, organization:, rate_card: categorized_rate_card, billing_interval_unit: "week",
        effective_from: Time.zone.parse("2027-01-01"), rate_properties: {"amount" => "5"})
    end

    it "keeps the unfiltered card and its filter card adjacent, unfiltered first" do
      result = execute_graphql(
        current_user: membership.user, current_organization: organization,
        permissions: required_permission, query:,
        variables: {contractId: contract.id}
      )

      codes = result["data"]["contractUsages"]["collection"].map { |row| row["rateCardCode"] }
      expect(codes.size).to eq(3)

      unfiltered_index = codes.index(rate_card.code)
      filtered_index = codes.index(filtered_rate_card.code)

      expect(filtered_index).to eq(unfiltered_index + 1)
    end
  end

  context "with a contract that has no usage" do
    it "returns an empty collection, not an error" do
      result = execute_graphql(
        current_user: membership.user, current_organization: organization,
        permissions: required_permission, query:, variables: {contractId: contract.id}
      )

      expect(result["data"]["contractUsages"]["collection"]).to eq([])
      expect(result["data"]["contractUsages"]["metadata"]["totalCount"]).to eq(0)
    end
  end

  context "when the contract belongs to another organization" do
    let(:contract) { create(:contract, organization: create(:organization)) }

    it "returns a not found error" do
      result = execute_graphql(
        current_user: membership.user, current_organization: organization,
        permissions: required_permission, query:, variables: {contractId: contract.id}
      )

      expect_graphql_error(result:, message: "Resource not found")
    end
  end

  context "with the product usage buckets", clickhouse: {clean_before: true} do
    include_context "with realtime usage availability"

    let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "EUR") }
    let(:contract) { create(:contract, organization:, customer:, started_at: Time.zone.parse("2027-01-01")) }
    let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: :count_agg) }
    let(:product) { create(:product, :standalone, :metered, organization:, billable_metric:) }
    let(:rate_card) { create(:rate_card, organization:, product:, billing_timing: :arrears, currency: "EUR") }

    before do
      ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = "product_events_raw"
      organization.update!(clickhouse_events_store: true, feature_flags: %w[product_catalog realtime_usage])
      organization.update!(realtime_usage_ingestion_started_at: Time.utc(2000), realtime_usage_serving_starts_at: Time.utc(2000))
      create(:contract_rate_card, organization:, contract:, rate_card:,
        effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1))
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2027-01-01"),
        rate_properties: {"amount" => "2"})
      # Set up before the segment opened on Feb 1, so nothing sends it back to the events.
      [billable_metric, product].each { it.update_columns(updated_at: Time.zone.parse("2027-01-15")) } # rubocop:disable Rails/SkipsModelValidations
      contract.update_columns(created_at: Time.zone.parse("2027-01-15")) # rubocop:disable Rails/SkipsModelValidations
      contract.applied_rate_cards.update_all(created_at: Time.zone.parse("2027-01-15")) # rubocop:disable Rails/SkipsModelValidations
      # A bucket and no event: the answer can only come from the buckets.
      create(:clickhouse_product_usage_bucket, contract:, product:, aggregation_type: "count",
        bucket: Time.zone.parse("2027-02-05"), last_event_at: Time.zone.parse("2027-02-05"), units: "5.0", events_count: 5)
      allow(Yabeda.realtime_usage.contract_usage_duration).to receive(:measure)
    end

    after { ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = nil }

    it "serves the usage from the buckets" do
      result = execute_graphql(
        current_user: membership.user, current_organization: organization,
        permissions: required_permission, query:, variables: {contractId: contract.id}
      )

      expect(result["data"]["contractUsages"]["collection"].sole).to include("units" => 5.0, "amountCents" => "1000")
      expect(Yabeda.realtime_usage.contract_usage_duration).to have_received(:measure).with({caller: "graphql", path: "buckets"}, anything)
    end
  end
end
