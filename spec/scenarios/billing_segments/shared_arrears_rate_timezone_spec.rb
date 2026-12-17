# frozen_string_literal: true

require "rails_helper"

RSpec.describe "A shared arrears rate on different contract calendars", :premium do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let(:boundary) { Time.utc(2027, 3, 16) }
  let(:march_windows) do
    {
      "utc" => ["UTC", Time.utc(2027, 3, 1), Time.utc(2027, 4, 1)],
      # New York's local midnight moves from 05:00Z to 04:00Z across DST.
      "new-york" => ["America/New_York", Time.utc(2027, 3, 1, 5), Time.utc(2027, 4, 1, 4)]
    }
  end

  around do |example|
    travel_to(Time.utc(2027, 2, 28))
    example.run
  ensure
    travel_back
  end

  before do
    create_metric({name: "Usage", code: "usage", aggregation_type: "sum_agg", field_name: "quantity"})
    api_call do
      post_with_token(organization, "/api/v2/products", {product: {
        name: "Usage", code: "usage", product_type: "metered", billable_metric_code: "usage"
      }})
    end
    api_call do
      post_with_token(organization, "/api/v2/rate_cards", {rate_card: {
        name: "Monthly usage", code: "monthly-usage", product_code: "usage", currency: "USD",
        billing_timing: "arrears", proration: false,
        rates: [{
          code: "opening", effective_from: "2027-03-01", rate_model: "standard",
          billing_interval_unit: "month", rate_properties: {amount: "1"}
        }]
      }})
    end
    api_call do
      post_with_token(organization, "/api/v2/plans", {plan: {name: "Shared", code: "shared", currency: "USD"}})
    end
    api_call do
      post_with_token(organization, "/api/v2/plans/shared/applied_rate_cards", {
        applied_rate_card: {rate_card_code: "monthly-usage"}
      })
    end

    march_windows.each do |external_id, (timezone, starts_at, _ends_at)|
      create_or_update_customer({external_id:, timezone:, currency: "USD"})
      api_call do
        post_with_token(organization, "/api/v2/contracts", {contract: {
          code: external_id, external_id:, external_customer_id: external_id, plan_code: "shared", started_at: starts_at.iso8601
        }})
      end
    end
    travel_to(Time.utc(2027, 3, 1, 6)) { clock_job { Clock::ActivateContractsJob.perform_now } }
  end

  it "switches both cards at UTC midnight without moving their local cycle boundaries" do
    travel_to(Time.utc(2027, 3, 10)) do
      rate = api_call do
        post_with_token(organization, "/api/v2/rate_cards/monthly-usage/rates", {rate: {
          code: "revised", effective_from: "2027-03-15T21:30:00-04:00", rate_model: "standard",
          billing_interval_unit: "month", rate_properties: {amount: "3"}
        }})
      end
      expect(rate.dig(:rate, :effective_from)).to eq(boundary.iso8601(6))
    end

    record_usage_and_check(boundary - 1.second, 2, [["1", 1, 2 * 100], ["3", 0, 0]])
    record_usage_and_check(boundary, 4, [["1", 1, 2 * 100], ["3", 1, 4 * 300]])

    march_windows.each do |external_id, (timezone, starts_at, ends_at)|
      travel_to(ends_at + 5.minutes) { clock_job { Clock::ScheduleBillingOperationsJob.perform_now } }

      contract = organization.contracts.find_by!(external_id:)
      expect(contract.applied_rate_cards.sole.billing_timezone).to eq(timezone)
      invoice = contract.customer.invoices.sole
      expect(invoice.total_amount_cents).to eq(2 * 100 + 4 * 300)
      expect(invoice.fees.map { |fee| [fee.rate_card_rate.code, fee.unit_amount_cents, fee.units, fee.amount_cents] })
        .to match_array([["opening", 100, 2, 2 * 100], ["revised", 300, 4, 4 * 300]])

      operation = invoice.billing_operations.sole
      expect(operation.billing_at).to eq(ends_at)
      expect(operation.segments.pluck(:started_at, :ended_at)).to eq([[starts_at, boundary], [boundary, ends_at]])
    end
  end

  def record_usage_and_check(at, quantity, expected_segments)
    travel_to(at) do
      march_windows.each do |external_id, (_timezone, starts_at, ends_at)|
        create_event({external_contract_id: external_id, code: "usage", timestamp: at.to_i, properties: {quantity:}})
        response_body = api_call do
          get_with_token(organization, "/api/v2/contracts/#{external_id}/current_usage", {apply_taxes: false})
        end
        usage = response_body.fetch(:current_usage).fetch(:rate_cards).sole
        expect(usage.values_at(:from_datetime, :to_datetime).map { |time| Time.iso8601(time) })
          .to eq([starts_at, BillingSegment.inclusive_end(ends_at)])
        segments = usage.fetch(:segments)
        expect(segments.pluck(:from_datetime).map { |time| Time.iso8601(time) }).to eq([starts_at, boundary])
        expect(segments.map { |segment| [segment.dig(:rate_properties, :amount), *segment.values_at(:events_count, :amount_cents)] })
          .to eq(expected_segments)
      end
    end
  end
end
