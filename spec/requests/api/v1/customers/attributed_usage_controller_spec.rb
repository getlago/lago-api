# frozen_string_literal: true

require "rails_helper"

RSpec.describe Api::V1::Customers::AttributedUsageController, clickhouse: true do
  include_context "with clickhouse availability"

  around { |example| travel_to(Time.zone.parse("2026-09-15 12:00:00")) { example.run } }

  let(:organization) { create(:organization, clickhouse_events_store: true, feature_flags: ["account_tree"]) }
  let(:customer) { create(:customer, organization:) }
  let(:plan) { create(:plan, organization:, interval: :monthly, amount_currency: "EUR") }
  let(:started_at) { Time.zone.parse("2026-08-01") }
  let(:subscription) { create(:subscription, :calendar, customer:, plan:, started_at:, subscription_at: started_at) }

  let(:tokens_metric) { create(:sum_billable_metric, organization:, code: "tokens", field_name: "tokens") }
  let(:requests_metric) { create(:billable_metric, organization:, code: "requests", aggregation_type: "count_agg") }
  let(:tokens_charge) { create(:standard_charge, plan:, billable_metric: tokens_metric, code: "tokens", properties: {"amount" => "0.5"}) }
  let(:requests_charge) { create(:standard_charge, plan:, billable_metric: requests_metric, code: "requests", properties: {"amount" => "2"}) }

  let(:events) do
    [
      {code: "tokens", value: 1000, labels: {"team" => "eng", "model" => "opus"}, properties: {"model" => "opus"}},
      {code: "tokens", value: 500, labels: {"team" => "eng", "model" => "sonnet"}, properties: {"model" => "sonnet"}},
      {code: "tokens", value: 2000, labels: {"team" => "data", "model" => "opus"}, properties: {"model" => "opus"}},
      {code: "requests", value: 1, labels: {"team" => "eng"}},
      {code: "tokens", value: 100, labels: {}}
    ]
  end

  def event_attributes(code:, value:, labels:, properties: {})
    {
      organization_id: organization.id,
      external_subscription_id: subscription.external_id,
      code:,
      timestamp: Time.zone.parse("2026-09-10"),
      transaction_id: SecureRandom.uuid,
      properties:,
      attribution_labels: labels,
      value: value.to_s,
      decimal_value: value
    }
  end

  before do
    create(:usage_attribution_type, organization:, code: "team")
    create(:flat_usage_attribution_type, organization:, code: "model")
    tokens_charge
    requests_charge
    rows = events.map { event_attributes(**it) }
    Clickhouse::EventsEnriched.insert_all(rows) # rubocop:disable Rails/SkipsModelValidations
  end

  describe "GET /api/v1/customers/:customer_external_id/attributed_usage" do
    subject { get_with_token(organization, "/api/v1/customers/#{customer_external_id}/attributed_usage", params) }

    let(:customer_external_id) { customer.external_id }
    let(:params) { {external_subscription_id: subscription.external_id, group_by: "team"} }

    include_examples "requires API permission", "attributed_usage", "read"

    it "returns the attributed usage of the level, in units" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:attributed_usage]).to include(
        lago_subscription_id: subscription.id,
        external_subscription_id: subscription.external_id,
        group_by: "team",
        basis: "units",
        from_datetime: "2026-09-01T00:00:00Z",
        to_datetime: "2026-09-30T23:59:59Z",
        currency: "EUR",
        split_filters_count: nil
      )
      expect(json[:attributed_usage][:rows].map { it.slice(:value, :rank, :events_count, :amount_cents) }).to eq(
        [
          {value: "data", rank: 1, events_count: 1, amount_cents: nil},
          {value: "eng", rank: 2, events_count: 3, amount_cents: nil}
        ]
      )
      expect(json[:attributed_usage][:rows].find { it[:value] == "eng" }[:charges_usage]).to match_array(
        [
          {
            lago_charge_id: tokens_charge.id,
            charge_code: "tokens",
            billable_metric_code: "tokens",
            lago_charge_filter_id: nil,
            charge_filter_values: nil,
            charge_filter_invoice_display_name: nil,
            units: "1500.0",
            amount_cents: nil,
            precise_amount_cents: nil,
            events_count: 2
          },
          {
            lago_charge_id: requests_charge.id,
            charge_code: "requests",
            billable_metric_code: "requests",
            lago_charge_filter_id: nil,
            charge_filter_values: nil,
            charge_filter_invoice_display_name: nil,
            units: "1.0",
            amount_cents: nil,
            precise_amount_cents: nil,
            events_count: 1
          }
        ]
      )
      expect(json[:attributed_usage][:unattributed]).to include(events_count: 1)
      expect(json[:attributed_usage][:totals]).to include(events_count: 5)
      expect(json[:meta]).to eq(current_page: 1, next_page: nil, prev_page: nil, total_pages: 1, total_count: 2)
    end

    context "with the amount basis and selected charges" do
      let(:params) do
        {external_subscription_id: subscription.external_id, group_by: "team", basis: "amount", charge_codes: ["tokens"]}
      end

      it "returns the amounts of the selected charges" do
        subject

        rows = json[:attributed_usage][:rows]
        expect(rows.map { it.slice(:value, :amount_cents, :precise_amount_cents) }).to eq(
          [
            {value: "data", amount_cents: 100_000, precise_amount_cents: "100000.0"},
            {value: "eng", amount_cents: 75_000, precise_amount_cents: "75000.0"}
          ]
        )
        expect(rows.flat_map { it[:charges_usage] }.pluck(:charge_code).uniq).to eq(["tokens"])
        expect(json[:attributed_usage][:totals]).to include(amount_cents: 180_000)
      end
    end

    context "with a split charge" do
      let(:billable_metric_filter) { create(:billable_metric_filter, billable_metric: tokens_metric, key: "model", values: %w[opus sonnet]) }
      let(:charge_filter) { create(:charge_filter, charge: tokens_charge, invoice_display_name: "Opus", properties: {"amount" => "1"}) }
      let(:params) do
        {
          external_subscription_id: subscription.external_id,
          group_by: "team",
          charge_codes: ["tokens"],
          split_charge_code: "tokens"
        }
      end

      before { create(:charge_filter_value, charge_filter:, billable_metric_filter:, values: ["opus"]) }

      it "returns one cell per filter and one for the default price" do
        subject

        cells = json[:attributed_usage][:rows].find { it[:value] == "eng" }[:charges_usage]
        expect(cells.map { it.slice(:lago_charge_filter_id, :charge_filter_values, :charge_filter_invoice_display_name, :units) }).to eq(
          [
            {lago_charge_filter_id: charge_filter.id, charge_filter_values: {model: ["opus"]}, charge_filter_invoice_display_name: "Opus", units: "1000.0"},
            {lago_charge_filter_id: nil, charge_filter_values: nil, charge_filter_invoice_display_name: nil, units: "500.0"}
          ]
        )
        expect(json[:attributed_usage][:split_filters_count]).to eq(1)
        expect(json[:attributed_usage][:rows].find { it[:value] == "eng" }[:split_charge_units]).to eq("1500.0") # opus 1000 + default 500
      end

      context "with an offset past the last filter" do
        let(:params) do
          {
            external_subscription_id: subscription.external_id,
            group_by: "team",
            charge_codes: ["tokens"],
            split_charge_code: "tokens",
            split_filters_offset: "1"
          }
        end

        it "returns the default price only" do
          subject

          cells = json[:attributed_usage][:rows].find { it[:value] == "eng" }[:charges_usage]
          expect(cells.map { it.slice(:lago_charge_filter_id, :units) }).to eq([{lago_charge_filter_id: nil, units: "500.0"}])
        end
      end

      context "with an invalid offset" do
        let(:params) do
          {external_subscription_id: subscription.external_id, group_by: "team", split_charge_code: "tokens", split_filters_offset: "first"}
        end

        it "returns a validation error" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:error_details]).to eq(split_filters_offset: ["value_is_out_of_range"])
        end
      end

      context "with an offset above the maximum" do
        let(:params) do
          {external_subscription_id: subscription.external_id, group_by: "team", split_charge_code: "tokens", split_filters_offset: "100000000000000000000"}
        end

        it "returns a validation error" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:error_details]).to eq(split_filters_offset: ["value_is_out_of_range"])
        end
      end

      context "with a zero-padded offset" do
        let(:params) do
          {external_subscription_id: subscription.external_id, group_by: "team", split_charge_code: "tokens", split_filters_offset: "08"}
        end

        it "reads it as a decimal number" do
          subject

          expect(response).to have_http_status(:success)
          cells = json[:attributed_usage][:rows].find { it[:value] == "eng" }[:charges_usage]
          expect(cells.map { it.slice(:lago_charge_filter_id, :units) }).to include({lago_charge_filter_id: nil, units: "500.0"})
        end
      end
    end

    context "with filters" do
      let(:params) do
        {external_subscription_id: subscription.external_id, group_by: "team", filters: {model: %w[opus haiku]}}
      end

      it "narrows the usage to the matching labels" do
        subject

        expect(json[:attributed_usage][:rows].map { it.slice(:value, :events_count) }).to eq(
          [{value: "data", events_count: 1}, {value: "eng", events_count: 1}]
        )
      end
    end

    context "with a custom window" do
      let(:params) do
        {
          external_subscription_id: subscription.external_id,
          group_by: "team",
          from_datetime: "2026-09-11T00:00:00Z",
          to_datetime: "2026-09-14T00:00:00Z"
        }
      end

      it "reads the window" do
        subject

        expect(json[:attributed_usage]).to include(from_datetime: "2026-09-11T00:00:00Z", to_datetime: "2026-09-14T00:00:00Z")
        expect(json[:attributed_usage][:rows]).to eq([])
        expect(json[:meta]).to eq(current_page: 0, next_page: nil, prev_page: nil, total_pages: 0, total_count: 0)
      end
    end

    context "with pagination" do
      let(:params) { {external_subscription_id: subscription.external_id, group_by: "team", page: 2, per_page: 1} }

      it "returns the requested page" do
        subject

        expect(json[:attributed_usage][:rows].map { it.slice(:value, :rank) }).to eq([{value: "eng", rank: 2}])
        expect(json[:meta]).to eq(current_page: 2, next_page: nil, prev_page: 1, total_pages: 2, total_count: 2)
      end
    end

    context "with a search" do
      let(:params) { {external_subscription_id: subscription.external_id, group_by: "team", search_term: "e", per_page: 1} }

      it "pages through the matching values" do
        subject

        expect(json[:attributed_usage][:rows].map { it.slice(:value, :rank) }).to eq([{value: "eng", rank: 2}])
        expect(json[:meta]).to eq(current_page: 1, next_page: nil, prev_page: nil, total_pages: 1, total_count: 1)
      end
    end

    context "with page=0, per_page above its own maximum and an invalid datetime" do
      let(:params) do
        {external_subscription_id: subscription.external_id, group_by: "team", from_datetime: "yesterday", page: 0, per_page: 101}
      end

      it "returns the per_page error only" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:error_details]).to eq(per_page: ["value_is_out_of_range"])
      end
    end

    context "without group_by" do
      let(:params) { {external_subscription_id: subscription.external_id} }

      it "returns a validation error" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:error_details]).to eq(group_by: ["value_is_mandatory"])
      end
    end

    context "with an invalid datetime" do
      let(:params) { {external_subscription_id: subscription.external_id, group_by: "team", from_datetime: "yesterday"} }

      it "returns a validation error" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:error_details]).to eq(from_datetime: ["invalid_date"])
      end
    end

    context "with per_page at its own maximum" do
      let(:params) { {external_subscription_id: subscription.external_id, group_by: "team", per_page: 100} }

      it "returns the attributed usage" do
        subject

        expect(response).to have_http_status(:success)
      end
    end

    context "with per_page above its own maximum" do
      let(:params) { {external_subscription_id: subscription.external_id, group_by: "team", per_page: 101} }

      it "returns a validation error on per_page" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:error_details]).to eq(per_page: ["value_is_out_of_range"])
      end
    end

    context "with per_page above its own maximum but within the API page size limit" do
      let(:params) { {external_subscription_id: subscription.external_id, group_by: "team", per_page: 150} }

      it "returns a validation error on per_page" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:error_details]).to eq(per_page: ["value_is_out_of_range"])
      end
    end

    context "with page=0 and a per_page that is not an integer" do
      let(:params) { {external_subscription_id: subscription.external_id, group_by: "team", page: 0, per_page: "abc"} }

      it "returns the first page with the default page size" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:meta]).to include(current_page: 1, prev_page: nil)
      end
    end

    context "with an organization page size limit below its own maximum" do
      let(:organization) do
        create(:organization, clickhouse_events_store: true, feature_flags: ["account_tree"], pagination_max_page_size: 50)
      end

      context "with per_page at the organization limit" do
        let(:params) { {external_subscription_id: subscription.external_id, group_by: "team", per_page: 50} }

        it "returns the attributed usage" do
          subject

          expect(response).to have_http_status(:success)
        end
      end

      context "with per_page above the organization limit" do
        let(:params) { {external_subscription_id: subscription.external_id, group_by: "team", per_page: 51} }

        it "returns a validation error on per_page" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:error_details]).to eq(per_page: ["value_is_out_of_range"])
        end
      end
    end

    context "with an organization page size limit below the default per_page" do
      let(:organization) do
        create(:organization, clickhouse_events_store: true, feature_flags: ["account_tree"], pagination_max_page_size: 10)
      end

      it "returns the attributed usage" do
        subject

        expect(response).to have_http_status(:success)
      end
    end

    context "with an organization page size limit above its own maximum" do
      let(:organization) do
        create(:organization, clickhouse_events_store: true, feature_flags: ["account_tree"], pagination_max_page_size: 1000)
      end
      let(:params) { {external_subscription_id: subscription.external_id, group_by: "team", per_page: 101} }

      it "returns a validation error on per_page" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:error_details]).to eq(per_page: ["value_is_out_of_range"])
      end
    end

    context "with an unknown customer and per_page above its own maximum" do
      let(:customer_external_id) { "unknown" }
      let(:params) { {external_subscription_id: subscription.external_id, group_by: "team", per_page: 101} }

      it "returns a validation error on per_page" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:error_details]).to eq(per_page: ["value_is_out_of_range"])
      end
    end

    context "when the query service rejects the request" do
      let(:params) { {external_subscription_id: subscription.external_id, group_by: "team", basis: "euros"} }

      it "returns its validation error" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:error_details]).to eq(basis: ["value_is_invalid"])
      end
    end

    context "when the query exceeds the ClickHouse limits" do
      before do
        allow(UsageAttributions::QueryService).to receive(:call)
          .and_return(UsageAttributions::QueryService::Result.new.service_failure!(code: "too_many_groups", message: "TOO_MANY_ROWS"))
      end

      it "asks to narrow the request" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(status: 422, error: "Unprocessable Entity", code: "too_many_groups")
      end
    end

    context "with an unknown charge code" do
      let(:params) { {external_subscription_id: subscription.external_id, group_by: "team", charge_codes: %w[tokens unknown]} }

      it "returns a not found error" do
        subject

        expect(response).to be_not_found_error("charge")
      end
    end

    context "with a blank charge code" do
      let(:params) { {external_subscription_id: subscription.external_id, group_by: "team", charge_codes: [""]} }

      it "returns a validation error" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:error_details]).to eq(charges: ["must_not_be_empty"])
      end
    end

    context "with an unknown split charge code" do
      let(:params) { {external_subscription_id: subscription.external_id, group_by: "team", split_charge_code: "unknown"} }

      it "returns a not found error" do
        subject

        expect(response).to be_not_found_error("charge")
      end
    end

    context "with an unknown customer" do
      let(:customer_external_id) { "unknown" }

      it "returns a not found error" do
        subject

        expect(response).to be_not_found_error("customer")
      end
    end

    context "with a terminated subscription" do
      let(:subscription) do
        create(:subscription, :calendar, customer:, plan:, started_at:, subscription_at: started_at,
          status: :terminated, terminated_at: Time.zone.parse("2026-09-12"))
      end

      it "returns the usage of its last period" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:attributed_usage]).to include(
          lago_subscription_id: subscription.id,
          from_datetime: "2026-09-01T00:00:00Z",
          to_datetime: "2026-09-12T00:00:00Z"
        )
        expect(json[:attributed_usage][:totals]).to include(events_count: 5)
      end

      context "when another subscription replaced it under the same external id" do
        let(:new_plan) { create(:plan, organization:, interval: :monthly, amount_currency: "EUR") }
        let(:new_subscription) do
          create(:subscription, :calendar, customer:, plan: new_plan, external_id: subscription.external_id,
            previous_subscription: subscription, started_at: subscription.terminated_at, subscription_at: started_at)
        end

        before { new_subscription }

        it "returns the usage of the active subscription by default" do
          subject

          expect(json[:attributed_usage]).to include(
            lago_subscription_id: new_subscription.id,
            from_datetime: "2026-09-12T00:00:00Z",
            to_datetime: "2026-09-30T23:59:59Z"
          )
          expect(json[:attributed_usage][:totals]).to include(events_count: 0)
        end

        context "when it is terminated too" do
          before { new_subscription.update!(status: :terminated, terminated_at: Time.zone.parse("2026-09-14")) }

          it "returns the usage of the last terminated subscription by default" do
            subject

            expect(json[:attributed_usage]).to include(
              lago_subscription_id: new_subscription.id,
              from_datetime: "2026-09-12T00:00:00Z",
              to_datetime: "2026-09-14T00:00:00Z"
            )
          end

          context "with a window before the change" do
            let(:params) { super().merge(from_datetime: "2026-09-10T00:00:00Z", to_datetime: "2026-09-11T00:00:00Z") }

            it "returns the usage of the first subscription" do
              subject

              expect(json[:attributed_usage]).to include(lago_subscription_id: subscription.id)
              expect(json[:attributed_usage][:totals]).to include(events_count: 5)
            end
          end
        end

        context "with a window before the change" do
          let(:params) { super().merge(from_datetime: "2026-09-10T00:00:00Z", to_datetime: "2026-09-11T00:00:00Z") }

          it "returns the usage of the terminated subscription" do
            subject

            expect(json[:attributed_usage]).to include(lago_subscription_id: subscription.id, to_datetime: "2026-09-11T00:00:00Z")
            expect(json[:attributed_usage][:totals]).to include(events_count: 5)
          end
        end

        context "with a window ending at the change" do
          let(:params) { super().merge(from_datetime: "2026-09-10T00:00:00Z", to_datetime: "2026-09-12T00:00:00Z") }

          it "returns the usage of the terminated subscription" do
            subject

            expect(json[:attributed_usage]).to include(lago_subscription_id: subscription.id)
          end
        end

        context "with a window across the change" do
          let(:params) { super().merge(from_datetime: "2026-09-10T00:00:00Z", to_datetime: "2026-09-14T00:00:00Z") }

          it "returns the usage of the active subscription, from its start" do
            subject

            expect(json[:attributed_usage]).to include(
              lago_subscription_id: new_subscription.id,
              from_datetime: "2026-09-12T00:00:00Z",
              to_datetime: "2026-09-14T00:00:00Z"
            )
            expect(json[:attributed_usage][:totals]).to include(events_count: 0)
          end
        end

        context "with a window between the two subscriptions" do
          let(:new_subscription) do
            create(:subscription, :calendar, customer:, plan: new_plan, external_id: subscription.external_id,
              started_at: subscription.terminated_at + 3.days, subscription_at: subscription.terminated_at + 3.days)
          end
          let(:params) { super().merge(from_datetime: "2026-09-13T00:00:00Z", to_datetime: "2026-09-14T00:00:00Z") }

          it "returns a validation error" do
            subject

            expect(response).to have_http_status(:unprocessable_content)
            expect(json[:error_details]).to eq(to_datetime: ["invalid_date_range"])
          end
        end

        context "with a window before both subscriptions" do
          let(:params) { super().merge(from_datetime: "2026-07-01T00:00:00Z", to_datetime: "2026-07-10T00:00:00Z") }

          it "returns a validation error" do
            subject

            expect(response).to have_http_status(:unprocessable_content)
            expect(json[:error_details]).to eq(to_datetime: ["invalid_date_range"])
          end
        end
      end
    end

    context "with a canceled subscription" do
      let(:subscription) { create(:subscription, customer:, plan:, started_at:, status: :canceled) }

      it "returns a not found error" do
        subject

        expect(response).to be_not_found_error("subscription")
      end
    end

    context "when the feature flag is disabled" do
      let(:organization) { create(:organization, clickhouse_events_store: true) }

      it "returns a forbidden error" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json[:code]).to eq("feature_unavailable")
      end
    end

    context "when the feature flag is disabled and per_page is above its own maximum" do
      let(:organization) { create(:organization, clickhouse_events_store: true) }
      let(:params) { {external_subscription_id: subscription.external_id, group_by: "team", per_page: 101} }

      it "returns a validation error on per_page" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:error_details]).to eq(per_page: ["value_is_out_of_range"])
      end
    end
  end
end
