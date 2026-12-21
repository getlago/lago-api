# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Recurring weighted sum across a monthly rate change", :premium do
  let_it_be(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let_it_be(:customer) { create(:customer, organization:, timezone: "UTC", currency: "USD") }
  let_it_be(:metric) { create(:weighted_sum_billable_metric, :recurring, organization:) }
  let_it_be(:product) { create(:product, :standalone, organization:, billable_metric: metric) }
  let_it_be(:rate_card) { create(:rate_card, organization:, product:, currency: "USD", billing_timing: "arrears", proration: false) }

  let(:plan) { create(:catalog_plan, organization:, currency: "USD") if origin == "plan" }
  let(:contract_path) { "/api/v2/contracts/weighted-usage" }
  let(:start) { Time.utc(2027, 1, 1) }
  let(:switch) { Time.utc(2027, 1, 16) }
  let(:second_event_at) { Time.utc(2027, 1, 21) }
  let(:close) { Time.utc(2027, 2, 1) }
  let(:next_close) { Time.utc(2027, 3, 1) }
  let(:first_model) { "standard" }
  let(:second_model) { "standard" }

  around do |example|
    travel_to(start - 1.day)
    example.run
  ensure
    travel_back
  end

  before do
    stub_pdf_generation
    create(:rate_card_rate, organization:, rate_card:, code: "first", effective_from: start,
      rate_model: first_model, rate_properties: linear_properties(first_model, 31))
    create(:rate_card_rate, organization:, rate_card:, code: "second", effective_from: switch,
      rate_model: second_model, rate_properties: linear_properties(second_model, 62))

    if plan
      api_call do
        post_with_token(organization, "/api/v2/plans/#{plan.code}/applied_rate_cards", {
          applied_rate_card: {rate_card_code: rate_card.code}
        })
      end
    end
    api_call do
      post_with_token(organization, "/api/v2/contracts", {contract: {
        code: "weighted-usage", external_id: "weighted-usage", external_customer_id: customer.external_id,
        plan_code: plan&.code, status: "draft", started_at: start.iso8601
      }.compact})
    end

    api_call do
      if plan
        put_with_token(organization, "#{contract_path}/applied_rate_cards/#{rate_card.code}", {applied_rate_card: {billing_scope:}})
      else
        post_with_token(organization, "#{contract_path}/applied_rate_cards", {applied_rate_card: {rate_card_code: rate_card.code, billing_scope:}})
      end
    end
    api_call { post_with_token(organization, "#{contract_path}/publish") }
    travel_to(start) { clock_job { Clock::ActivateContractsJob.perform_now } }
  end

  %w[plan direct].product(%w[cycle segment]).each do |attachment, scope|
    context "with #{attachment} attachment and #{scope} billing" do
      let(:origin) { attachment }
      let(:billing_scope) { scope }

      it "prices January against 31 days and carries 20 active units into February" do
        record_usage(start, 10)
        bill_at(switch)

        # 10 units for 15 days at $31/31. Segment billing collects this before the second event.
        first_cents = 10 * 15 * 100
        expect(invoices.pluck(:total_amount_cents)).to eq(segment_scope? ? [first_cents] : [])
        first_fee = invoices.sole.fees.sole if segment_scope?
        first_fee_snapshot = first_fee&.attributes

        record_usage(second_event_at, 10)

        # Before the second event, project the opening 10 units to the end of the 16-day segment.
        # After the event, project 20 units for its remaining 11 days and keep the first 5 days at 10.
        second_cents = (10 * 5 + 20 * 11) * 200
        old_usage = segment_scope? ? [] : [[first_cents, 1]]
        expect(projected_usage(second_event_at - 1.day)).to eq(old_usage + [[10 * 16 * 200, 0]])
        expect(projected_usage(second_event_at + 1.day)).to eq(old_usage + [[second_cents, 1]])

        bill_at(close)
        expect(invoices.pluck(:total_amount_cents)).to eq(invoice_totals(first_cents, second_cents))
        expect(fee_rows(invoices).map { |rate, _, cents, count, coverage| [rate, cents, count, coverage] }).to eq([
          ["first", first_cents, 1, fee_coverage(start, switch)],
          ["second", second_cents, 1, fee_coverage(switch, close)]
        ])
        expect(first_fee.reload.attributes).to eq(first_fee_snapshot) if first_fee
        expect { bill_at(close) }.not_to change { invoices.pluck(:id) }

        bill_at(next_close)
        # No February events; the opening 20-unit balance is active for the whole cycle at $62.
        expect(invoices.pluck(:total_amount_cents)).to eq(invoice_totals(first_cents, second_cents) + [20 * 6200])
        expect(fee_rows([invoices.last])).to eq([["second", 20, 20 * 6200, 0, fee_coverage(close, next_close)]])
        expect { bill_at(next_close) }.not_to change { invoices.pluck(:id) }
      end

      models = %w[standard graduated volume package percentage graduated_percentage]
      models.product(models).each do |before_model, after_model|
        context "when #{before_model} changes to #{after_model}" do
          let(:first_model) { before_model }
          let(:second_model) { after_model }

          it "bills the same weighted units and amounts at both linear rates" do
            record_usage(start, 31)
            bill_at(switch)

            first_units = 31 * 15 / 31
            first_cents = first_units * 3100
            expect(invoices.pluck(:total_amount_cents)).to eq(segment_scope? ? [first_cents] : [])

            record_usage(second_event_at, 31)
            bill_at(close)

            # 31 units for five days, then 62 units for eleven days, all divided by January's 31 days.
            second_units = (31 * 5 + 62 * 11) / 31
            second_cents = second_units * 6200
            expect(invoices.pluck(:total_amount_cents)).to eq(invoice_totals(first_cents, second_cents))
            expect(fee_rows(invoices)).to eq([
              ["first", first_units, first_cents, 1, fee_coverage(start, switch)],
              ["second", second_units, second_cents, 1, fee_coverage(switch, close)]
            ])
          end
        end
      end
    end
  end

  def linear_properties(model, price)
    bounds = {from_value: 0, to_value: nil, flat_amount: "0"}
    percentage = (price * 100).to_s
    case model
    when "standard" then {amount: price.to_s}
    when "graduated" then {graduated_ranges: [bounds.merge(per_unit_amount: price.to_s)]}
    when "volume" then {volume_ranges: [bounds.merge(per_unit_amount: price.to_s)]}
    when "package" then {amount: price.to_s, package_size: 1, free_units: 0}
    when "percentage" then {rate: percentage}
    when "graduated_percentage" then {graduated_percentage_ranges: [bounds.merge(rate: percentage)]}
    end
  end

  def record_usage(at, value)
    travel_to(at) do
      create_event({code: metric.code, external_contract_id: "weighted-usage", timestamp: at.to_i, properties: {value:}})
    end
  end

  def projected_usage(at)
    travel_to(at) do
      usage = api_call { get_with_token(organization, "#{contract_path}/current_usage", {apply_taxes: false}) }
      usage.fetch(:current_usage).fetch(:rate_cards).sole.fetch(:segments).pluck(:amount_cents, :events_count)
    end
  end

  def bill_at(at)
    travel_to(at + 5.minutes) { clock_job { BillingOperations::ScheduleJob.perform_now(customer.id) } }
  end

  def invoices
    customer.invoices.order(:created_at, :id)
  end

  def segment_scope?
    billing_scope == "segment"
  end

  def invoice_totals(first_cents, second_cents)
    segment_scope? ? [first_cents, second_cents] : [first_cents + second_cents]
  end

  def fee_rows(bills)
    bills.flat_map do |invoice|
      invoice.fees.order(Arel.sql("properties->>'from_datetime'")).map do |fee|
        [fee.rate_card_rate.code, fee.units, fee.amount_cents, fee.events_count, fee.properties.values_at("from_datetime", "to_datetime")]
      end
    end
  end

  def fee_coverage(from, to)
    [from.iso8601(6), BillingSegment.inclusive_end(to).utc.iso8601(6)]
  end
end
