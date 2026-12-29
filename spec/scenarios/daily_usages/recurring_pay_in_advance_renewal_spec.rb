# frozen_string_literal: true

require "rails_helper"

# Seats are billed when they are added, then all of them again on each renewal invoice.
# The last day of a period is computed from the renewal invoice.
describe "Daily Usages: last day of a period with seats paid in advance", :premium do
  let(:organization) { create(:organization, webhook_url: nil, email_settings: [], premium_integrations: ["revenue_analytics"]) }
  let(:customer) { create(:customer, organization:) }
  let(:billable_metric) { create(:unique_count_billable_metric, :recurring, organization:, code: "seats", field_name: "seat_id") }
  let(:subscription) { organization.subscriptions.sole }
  let(:invoiceable) { true }
  let(:interval) { "monthly" }
  let(:other_charges) { [] }

  def send_seat(seat_id, operation_type)
    create_event({
      code: billable_metric.code,
      transaction_id: SecureRandom.uuid,
      external_subscription_id: subscription.external_id,
      properties: {seat_id:, operation_type:}
    })
  end

  # Billing runs just after midnight in the customer's timezone
  def local_time(year, month, day, hour = 0, minute = 10)
    ActiveSupport::TimeZone[customer.applicable_timezone].local(year, month, day, hour, minute)
  end

  def usage_on(date)
    usage = subscription.daily_usages.find_by!(usage_date: date).usage
    charge_usage = usage["charges_usage"].sole
    [BigDecimal(charge_usage["units"]).to_i, charge_usage["amount_cents"], usage["amount_cents"]]
  end

  before do
    travel_to(local_time(2025, 1, 1, 1, 0)) do
      create_plan({
        name: "Seats",
        code: "seats",
        interval:,
        bill_charges_monthly: interval == "yearly",
        amount_cents: 0,
        amount_currency: "EUR",
        pay_in_advance: false,
        charges: [{
          billable_metric_id: billable_metric.id,
          charge_model: "standard",
          pay_in_advance: true,
          invoiceable:,
          prorated: true,
          properties: {amount: "28"}
        }, *other_charges]
      })

      create_subscription({
        external_customer_id: customer.external_id,
        external_id: "sub_seats",
        plan_code: "seats",
        billing_time: "calendar"
      })
    end

    travel_to(DateTime.new(2025, 1, 1, 12)) { %w[a b].each { send_seat(it, "add") } }
    travel_to(local_time(2025, 2, 1)) { perform_billing }

    travel_to(DateTime.new(2025, 2, 10, 12)) { send_seat("c", "add") }
    travel_to(local_time(2025, 2, 28)) { perform_usage_update }
    travel_to(local_time(2025, 3, 1)) { perform_billing }
  end

  it "counts the seats added during the period once" do
    # 2 seats for 28 days + 1 seat added on Feb 10, for 19 of 28 days
    expected_usage = [3, 2 * 2800 + 1900, 2 * 2800 + 1900]

    expect(usage_on(Date.new(2025, 1, 31))).to eq([2, 2 * 2800, 2 * 2800])
    expect(usage_on(Date.new(2025, 2, 27))).to eq(expected_usage)
    expect(usage_on(Date.new(2025, 2, 28))).to eq(expected_usage)
  end

  it "has no usage left to report on the last day" do
    diff = subscription.daily_usages.find_by!(usage_date: Date.new(2025, 2, 28)).usage_diff

    expect(diff["amount_cents"]).to eq(0)
    expect(BigDecimal(diff["charges_usage"].sole["units"])).to eq(0)
  end

  it "keeps the seats of a period without events" do
    travel_to(local_time(2025, 4, 1)) { perform_billing }

    expect(usage_on(Date.new(2025, 3, 31))).to eq([3, 3 * 2800, 3 * 2800])
  end

  it "takes a seat removed on the last day into account" do
    travel_to(DateTime.new(2025, 3, 31, 12)) { send_seat("a", "remove") }
    travel_to(local_time(2025, 4, 1)) { perform_billing }

    expect(usage_on(Date.new(2025, 3, 31))).to eq([2, 2 * 2800, 2 * 2800])
  end

  it "reports the same usage as the daily job after a removal" do
    travel_to(DateTime.new(2025, 3, 30, 12)) { send_seat("a", "remove") }
    travel_to(local_time(2025, 3, 31)) { perform_usage_update }
    travel_to(local_time(2025, 4, 1)) { perform_billing }

    expect(usage_on(Date.new(2025, 3, 30))).to eq([2, 2 * 2800, 2 * 2800])
    expect(usage_on(Date.new(2025, 3, 31))).to eq(usage_on(Date.new(2025, 3, 30)))
  end

  context "when the charge is not invoiceable" do
    let(:invoiceable) { false }

    it "counts all the seats" do
      expect(usage_on(Date.new(2025, 2, 28))).to eq([3, 2 * 2800 + 1900, 2 * 2800 + 1900])
    end
  end

  context "when the plan also has a charge paid in arrears" do
    let(:calls) { create(:sum_billable_metric, organization:, code: "calls", field_name: "count") }
    let(:other_charges) { [{billable_metric_id: calls.id, charge_model: "standard", pay_in_advance: false, properties: {amount: "1"}}] }

    it "counts the usage of both charges once" do
      travel_to(DateTime.new(2025, 3, 10, 12)) do
        create_event({
          code: calls.code,
          transaction_id: SecureRandom.uuid,
          external_subscription_id: subscription.external_id,
          properties: {count: 5}
        })
      end
      travel_to(local_time(2025, 4, 1)) { perform_billing }

      usage = subscription.daily_usages.find_by!(usage_date: Date.new(2025, 3, 31)).usage
      units = usage["charges_usage"].to_h { [it["billable_metric"]["code"], BigDecimal(it["units"]).to_i] }

      expect(units).to eq("seats" => 3, "calls" => 5)
      expect(usage["amount_cents"]).to eq(3 * 2800 + 500)
    end
  end

  context "when a yearly plan bills its charges monthly" do
    let(:interval) { "yearly" }

    it "counts the seats added during the month once" do
      expect(usage_on(Date.new(2025, 2, 28))).to eq([3, 2 * 2800 + 1900, 2 * 2800 + 1900])
    end
  end

  shared_examples "a customer in another timezone" do
    it "counts the seats added during each period once" do
      travel_to(local_time(2025, 4, 1)) { perform_billing }
      travel_to(DateTime.new(2025, 4, 10, 12)) { send_seat("d", "add") }
      travel_to(local_time(2025, 4, 30)) { perform_usage_update }
      travel_to(local_time(2025, 5, 1)) { perform_billing }

      # 2 seats for 28 days + 1 seat added on Feb 10, for 19 of 28 days
      february_usage = [3, 2 * 2800 + 1900, 2 * 2800 + 1900]
      # 3 seats for 30 days + 1 seat added on Apr 10, for 21 of 30 days
      april_usage = [4, 3 * 2800 + 1960, 3 * 2800 + 1960]

      expect(usage_on(Date.new(2025, 2, 27))).to eq(february_usage)
      expect(usage_on(Date.new(2025, 2, 28))).to eq(february_usage)
      expect(usage_on(Date.new(2025, 3, 31))).to eq([3, 3 * 2800, 3 * 2800])
      expect(usage_on(Date.new(2025, 4, 29))).to eq(april_usage)
      expect(usage_on(Date.new(2025, 4, 30))).to eq(april_usage)
    end
  end

  context "when the customer is behind UTC" do
    let(:customer) { create(:customer, organization:, timezone: "America/New_York") }

    it_behaves_like "a customer in another timezone"
  end

  context "when the customer is ahead of UTC" do
    let(:customer) { create(:customer, organization:, timezone: "Asia/Tokyo") }

    it_behaves_like "a customer in another timezone"
  end
end
