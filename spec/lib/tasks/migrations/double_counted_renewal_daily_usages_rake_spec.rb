# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "migrations:double_counted_renewal_daily_usages", :premium, :time_travel, transaction: false, type: :request, with_pdf_generation_stub: true do # rubocop:disable RSpec/DescribeClass
  let(:task) { Rake::Task["migrations:double_counted_renewal_daily_usages"] }
  let(:organization) { create(:organization, webhook_url: nil, email_settings: [], premium_integrations: ["revenue_analytics"]) }
  let(:customer) { create(:customer, organization:) }
  let(:seats) { create(:unique_count_billable_metric, :recurring, organization:, code: "seats", field_name: "seat_id") }
  let(:calls) { create(:sum_billable_metric, organization:, code: "calls", field_name: "count") }
  let(:seats_charge) { organization.charges.find_by!(billable_metric: seats) }
  let(:calls_charge) { organization.charges.find_by!(billable_metric: calls) }
  let(:external_ids) { ["sub_seats"] }
  let(:subscription) { organization.subscriptions.find_by!(external_id: "sub_seats") }
  let(:daily_usage) { last_daily_usage(subscription) }
  let(:midnight) { 0 } # UTC hour at which a day starts for the customer, negative when it is on the day before
  let(:last_day_seats) { [] }
  let(:other_charges) { [] }
  let(:env) { {"ORGANIZATION_ID" => organization.id, "FROM_DATE" => "2025-02-15", "DRY_RUN" => "false"} }

  def send_usage(code, properties)
    external_ids.each do |external_subscription_id|
      create_event({code:, transaction_id: SecureRandom.uuid, external_subscription_id:, properties:})
    end
  end

  def start_of_day(month, day)
    DateTime.new(2025, month, day, 0, 10) + midnight.hours
  end

  def last_daily_usage(subscription)
    subscription.daily_usages.find_by!(usage_date: Date.new(2025, 2, 28))
  end

  def run_task
    task.reenable
    previous_env = env.keys.index_with { ENV[it] }
    ENV.update(env)
    output = StringIO.new
    $stdout = output
    task.invoke
    output.string
  ensure
    $stdout = STDOUT
    ENV.update(previous_env)
  end

  def seats_usage(usage)
    charge_usage = usage["charges_usage"].find { it["charge"]["lago_id"] == seats_charge.id }
    [BigDecimal(charge_usage["units"]).to_i, charge_usage["amount_cents"]]
  end

  # Writes the row as before the fix: 1 seat added + 3 seats renewed, with the taxes of the invoice
  def double_count(daily_usage)
    usage = daily_usage.usage.deep_dup
    charge_usage = usage["charges_usage"].find { it["charge"]["lago_id"] == seats_charge.id }
    charge_usage["units"] = "4.0"
    charge_usage["amount_cents"] = 1900 + 3 * 2800
    usage["amount_cents"] = usage["charges_usage"].sum { it["amount_cents"] }
    usage["taxes_amount_cents"] = usage["amount_cents"] / 5
    usage["total_amount_cents"] = usage["amount_cents"] + usage["taxes_amount_cents"]
    daily_usage.update!(usage:, usage_diff: usage, updated_at: Time.zone.parse("2025-03-01 00:10:00"))
  end

  before do
    Rake.application.rake_require("tasks/migrations/double_counted_renewal_daily_usages")
    Rake::Task.define_task(:environment)

    travel_to(DateTime.new(2025, 1, 1, 1)) do
      create_plan({
        name: "Seats",
        code: "seats",
        interval: "monthly",
        amount_cents: 0,
        amount_currency: "EUR",
        pay_in_advance: false,
        charges: [
          {billable_metric_id: seats.id, charge_model: "standard", pay_in_advance: true, prorated: true, properties: {amount: "28"}},
          {billable_metric_id: calls.id, charge_model: "standard", pay_in_advance: false, properties: {amount: "1"}},
          *other_charges
        ]
      })
      external_ids.each do |external_id|
        create_subscription({external_customer_id: customer.external_id, external_id:, plan_code: "seats", billing_time: "calendar"})
      end
    end

    travel_to(DateTime.new(2025, 1, 1, 12)) { %w[a b].each { send_usage("seats", {seat_id: it, operation_type: "add"}) } }
    travel_to(start_of_day(2, 1)) { perform_billing }
    travel_to(DateTime.new(2025, 2, 10, 12)) do
      send_usage("seats", {seat_id: "c", operation_type: "add"})
      send_usage("calls", {count: 5})
      send_usage("licenses", {license_id: "a", operation_type: "add"}) if other_charges.any?
    end
    travel_to(start_of_day(2, 28)) { perform_usage_update }
    travel_to(DateTime.new(2025, 2, 28, 20)) { last_day_seats.each { send_usage("seats", {seat_id: it, operation_type: "add"}) } }
    travel_to(start_of_day(3, 1)) { perform_billing }
    travel_to(start_of_day(4, 1)) { perform_billing }
    travel_back

    organization.subscriptions.each { double_count(last_daily_usage(it)) }
  end

  it "repairs the double-counted row in place, and leaves it on a second run" do
    other_daily_usages = subscription.daily_usages.where.not(id: daily_usage.id).order(:usage_date)
    others_before = other_daily_usages.map(&:attributes)

    output = run_task

    expect(output).to include("#{daily_usage.id} subscription=#{subscription.id} usage_date=2025-02-28 repaired")
    expect(output).to include("units=4.0->3.0 amount_cents=10300->7500")
    expect(output).to include("row amount_cents=10800->8000 taxes_amount_cents=2160->0 total_amount_cents=12960->8000")
    expect(output).to include("Summary: repaired=1")

    repaired = DailyUsage.find(daily_usage.id)
    # 2 seats for 28 days + 1 seat added on Feb 10, for 19 of 28 days, and 5 calls
    expect(seats_usage(repaired.usage)).to eq([3, 2 * 2800 + 1900])
    expect(repaired.usage["amount_cents"]).to eq(2 * 2800 + 1900 + 500)
    expect(repaired.usage_diff["amount_cents"]).to eq(0)
    expect(repaired.updated_at).to be_within(1.minute).of(Time.current)
    expect(other_daily_usages.reload.map(&:attributes)).to eq(others_before)

    expect { expect(run_task).to include("nothing to repair") }.not_to change { repaired.reload.attributes }
  end

  context "when DRY_RUN is not set" do
    let(:env) { super().except("DRY_RUN") }

    it "lists the row and writes nothing" do
      output = nil
      expect { output = run_task }.not_to change { DailyUsage.order(:id).map(&:attributes) }

      expect(output).to include("DRY RUN", "#{daily_usage.id} subscription=#{subscription.id} usage_date=2025-02-28 to_repair")
      expect(output).to include("units=4.0->3.0 amount_cents=10300->7500", "Summary: to_repair=1")
      expect(output).to include("row amount_cents=10800->8000 taxes_amount_cents=2160->0 total_amount_cents=12960->8000")
    end
  end

  context "when another charge of the plan was edited since" do
    before { calls_charge.update!(properties: {amount: "2"}) }

    it "only repairs the double-counted charge" do
      expect(run_task).to include("Summary: repaired=1")

      usage = daily_usage.reload.usage
      expect(seats_usage(usage)).to eq([3, 2 * 2800 + 1900])
      expect(usage["charges_usage"].find { it["charge"]["lago_id"] == calls_charge.id }["amount_cents"]).to eq(500)
      expect(usage["amount_cents"]).to eq(2 * 2800 + 1900 + 500)
    end
  end

  context "when no usage is found anymore" do
    before do
      allow(Invoices::CustomerUsageService).to receive(:call).and_wrap_original do |original, **args|
        original.call(**args).tap { it.usage.fees = [] }
      end
    end

    it "does not report the row as repaired" do
      output = nil
      expect { output = run_task }.not_to change { daily_usage.reload.attributes }

      expect(output).to include("Summary: skipped_no_usage=1")
    end
  end

  context "when the renewed charge was deleted since" do
    before { seats_charge.discard! }

    it "skips the row" do
      output = nil
      expect { output = run_task }.not_to change { daily_usage.reload.attributes }

      expect(output).to include("#{daily_usage.id} subscription=#{subscription.id} usage_date=2025-02-28 skipped_no_usage")
      expect(output).to include("Summary: skipped_no_usage=1")
    end
  end

  context "when the customer's timezone changed since" do
    before { customer.update!(timezone: "Asia/Tokyo") }

    it "repairs the row and keeps its dates" do
      dates = daily_usage.attributes.slice("usage_date", "from_datetime", "to_datetime")

      expect(run_task).to include("usage_date=2025-02-28 repaired", "Summary: repaired=1")

      daily_usage.reload
      expect(seats_usage(daily_usage.usage).first).to eq(3)
      expect(daily_usage.attributes).to include(dates)
      expect(BigDecimal(daily_usage.usage_diff["charges_usage"].find { it["charge"]["lago_id"] == seats_charge.id }["units"])).to eq(0)
    end
  end

  context "when seats were added after the last day ended in the new timezone" do
    let(:last_day_seats) { ["d"] }

    before do
      # 2 seats added + 4 seats renewed
      daily_usage.usage["charges_usage"].find { it["charge"]["lago_id"] == seats_charge.id }["units"] = "6.0"
      daily_usage.save!
      customer.update!(timezone: "Asia/Tokyo")
    end

    it "keeps these seats" do
      expect(run_task).to include("units=6.0->4.0", "Summary: repaired=1")
      expect(customer.reload.timezone).to eq("Asia/Tokyo")
    end
  end

  # The period of Kolkata starts and ends at half past the hour
  {"America/New_York" => 5, "Asia/Tokyo" => -9, "Asia/Kolkata" => -5.5}.each do |timezone, hour|
    context "when the customer moved from #{timezone} to UTC" do
      let(:customer) { create(:customer, organization:, timezone:) }
      let(:midnight) { hour }

      before { customer.update!(timezone: "UTC") }

      it "repairs the row and keeps its dates" do
        dates = daily_usage.attributes.slice("usage_date", "from_datetime", "to_datetime")

        expect(run_task).to include("usage_date=2025-02-28 repaired", "Summary: repaired=1")
        expect(seats_usage(daily_usage.reload.usage).first).to eq(3)
        expect(daily_usage.attributes).to include(dates)
      end
    end
  end

  {"Europe/Paris" => -1, "America/New_York" => 5}.each do |timezone, hours|
    context "when the draft was computed again after a move from UTC to #{timezone}" do
      before do
        renewal = subscription.invoice_subscriptions.find_by!(invoicing_reason: :subscription_periodic, timestamp: Date.new(2025, 3, 1).all_day)
        renewal.update!(
          charges_from_datetime: renewal.charges_from_datetime + hours.hours,
          charges_to_datetime: renewal.charges_to_datetime + hours.hours
        )
        customer.update!(timezone:)
      end

      it "repairs the row and keeps its dates" do
        dates = daily_usage.attributes.slice("usage_date", "from_datetime", "to_datetime")

        expect(run_task).to include("usage_date=2025-02-28 repaired", "units=4.0->3.0", "Summary: repaired=1")
        expect(daily_usage.reload.attributes).to include(dates)
      end
    end
  end

  context "when the invoice has the timezone before a change and the row the one after" do
    let(:customer) { create(:customer, organization:, timezone: "Europe/Paris") }
    let(:midnight) { -1 }

    before { subscription.invoices.find_each { it.update!(timezone: "UTC") } }

    it "repairs the row" do
      expect(run_task).to include("usage_date=2025-02-28 repaired", "units=4.0->3.0", "Summary: repaired=1")
    end
  end

  context "when the clocks changed during a period billed in the previous timezone" do
    let(:customer) { create(:customer, organization:, timezone: "Europe/Paris") }
    let(:midnight) { -1 }
    let(:march_usage) { subscription.daily_usages.find_by!(usage_date: Date.new(2025, 3, 31)) }
    let(:env) { super().merge("FROM_DATE" => "2025-03-15") }

    before do
      travel_to(DateTime.new(2025, 4, 10, 12)) do
        create(
          :charge_fee,
          organization:,
          subscription:,
          charge: seats_charge,
          invoice: nil,
          units: 1,
          pay_in_advance: true,
          pay_in_advance_event_transaction_id: SecureRandom.uuid,
          properties: {
            "charges_from_datetime" => march_period.charges_from_datetime.iso8601(3),
            "charges_to_datetime" => march_period.charges_to_datetime.iso8601(3)
          }
        )
      end
      double_count(march_usage)
      customer.update!(timezone: "UTC")
    end

    def march_period
      subscription.invoice_subscriptions.find_by!(charges_to_datetime: DateTime.new(2025, 3, 31, 12)..DateTime.new(2025, 4, 1, 12))
    end

    it "repairs the row" do
      expect(march_usage.to_datetime - march_usage.from_datetime).to eq(31.days - 1.hour - 1.second)

      expect(run_task).to include("usage_date=2025-03-31 repaired", "Summary: repaired=1")
      expect(seats_usage(march_usage.reload.usage).first).to eq(3)
    end
  end

  context "when the dates of the period are not found anymore" do
    before { subscription.update!(billing_time: :anniversary, subscription_at: DateTime.new(2025, 1, 15)) }

    it "skips the row" do
      output = nil
      expect { output = run_task }.not_to change { daily_usage.reload.attributes }

      expect(output).to include("Summary: skipped_period_changed=1")
    end
  end

  context "when the row holds fewer units than its events" do
    before do
      daily_usage.usage["charges_usage"].find { it["charge"]["lago_id"] == seats_charge.id }["units"] = "2.0"
      daily_usage.save!
    end

    it "leaves the row" do
      expect { expect(run_task).to include("nothing to repair") }.not_to change { daily_usage.reload.attributes }
    end
  end

  context "when the row does not hold the charge" do
    before do
      daily_usage.usage["charges_usage"].reject! { it["charge"]["lago_id"] == seats_charge.id }
      daily_usage.save!
    end

    it "leaves the row" do
      expect { expect(run_task).to include("nothing to repair") }.not_to change { daily_usage.reload.attributes }
    end
  end

  context "when only one of two charges with added units is double-counted" do
    let(:last_day_seats) { ["d"] }
    let(:licenses) { create(:unique_count_billable_metric, :recurring, organization:, code: "licenses", field_name: "license_id") }
    let(:other_charges) do
      [{billable_metric_id: licenses.id, charge_model: "standard", pay_in_advance: true, prorated: true, properties: {amount: "10"}}]
    end
    let(:licenses_charge) { organization.charges.find_by!(billable_metric: licenses) }

    def licenses_usage
      daily_usage.reload.usage["charges_usage"].find { it["charge"]["lago_id"] == licenses_charge.id }
    end

    before do
      daily_usage.usage["charges_usage"].find { it["charge"]["lago_id"] == seats_charge.id }["units"] = "6.0"
      daily_usage.save!
    end

    it "only replaces this charge" do
      expect(licenses_usage["units"].to_i).to eq(1)

      output = nil
      expect { output = run_task }.not_to change { licenses_usage }

      expect(output).to include("charge=#{seats_charge.id} units=6.0->4.0", "Summary: repaired=1")
      expect(output).not_to include("charge=#{licenses_charge.id}")
    end
  end

  context "when the customer is 13 hours ahead of UTC" do
    let(:customer) { create(:customer, organization:, timezone: "Pacific/Auckland") }
    let(:midnight) { -13 }

    it "repairs the last day and leaves the day before" do
      day_before = subscription.daily_usages.find_by!(usage_date: Date.new(2025, 2, 27))

      expect { expect(run_task).to include("usage_date=2025-02-28 repaired", "Summary: repaired=1") }
        .not_to change { day_before.reload.attributes }
      expect(seats_usage(daily_usage.reload.usage).first).to eq(3)
    end
  end

  context "when a renewal has no daily usage on its last day" do
    before { daily_usage.destroy! }

    it "lists the renewal" do
      expect(run_task).to include("subscription=#{subscription.id} usage_date=2025-02-28 no_daily_usage", "Summary: no_daily_usage=1")
    end

    it "lists the renewal when the timezone changed since" do
      customer.update!(timezone: "Asia/Tokyo")

      expect(run_task).to include("subscription=#{subscription.id} usage_date=2025-02-28 no_daily_usage", "Summary: no_daily_usage=1")
    end
  end

  context "when the renewal fee changed after the row was written" do
    let(:renewal) { subscription.invoice_subscriptions.find_by!(invoicing_reason: :subscription_periodic, timestamp: Date.new(2025, 3, 1).all_day) }
    let(:renewal_fee) { renewal.invoice.fees.charge.find_by!(charge: seats_charge) }

    it "repairs the row when the fee has no units anymore" do
      renewal_fee.update!(units: 0, amount_cents: 0)

      expect(run_task).to include("units=4.0->3.0", "Summary: repaired=1")
    end

    it "repairs the row when the fee was removed with the end of the subscription" do
      renewal_fee.destroy!
      travel_to(DateTime.new(2025, 4, 10, 12)) { terminate_subscription(subscription) }

      expect(run_task).to include("units=4.0->3.0 amount_cents=10300->7500", "Summary: repaired=1")
    end
  end

  context "when two renewal invoices close the same period" do
    before do
      customer.update!(timezone: "Asia/Tokyo")
      renewal = subscription.invoice_subscriptions.find_by!(invoicing_reason: :subscription_periodic, timestamp: Date.new(2025, 3, 1).all_day)
      renewal.dup.update!(invoice: create(:invoice, organization:, customer:, timezone: "Asia/Tokyo", voided_invoice_id: renewal.invoice_id), regenerated_invoice_id: renewal.invoice_id)
    end

    it "lists the row once" do
      env["DRY_RUN"] = "true"

      expect(run_task).to include("Summary: to_repair=1")
    end
  end

  context "when FROM_DATE is after the end of the period" do
    let(:env) { super().merge("FROM_DATE" => "2025-03-02") }

    it "leaves the row" do
      expect { expect(run_task).to include("nothing to repair") }.not_to change { daily_usage.reload.attributes }
    end
  end

  context "when SUBSCRIPTION_IDS lists one of two subscriptions" do
    let(:external_ids) { %w[sub_seats sub_other] }
    let(:env) { super().merge("SUBSCRIPTION_IDS" => subscription.id) }

    it "only repairs the row of this subscription" do
      other_daily_usage = last_daily_usage(organization.subscriptions.find_by!(external_id: "sub_other"))

      expect { expect(run_task).to include("Summary: repaired=1") }.not_to change { other_daily_usage.reload.attributes }
      expect(seats_usage(daily_usage.reload.usage)).to eq([3, 2 * 2800 + 1900])
    end
  end

  context "when the customer is behind UTC" do
    let(:customer) { create(:customer, organization:, timezone: "America/New_York") }
    let(:midnight) { 5 }

    it "repairs the row" do
      expect(run_task).to include("usage_date=2025-02-28 repaired", "Summary: repaired=1")
      expect(seats_usage(daily_usage.reload.usage)).to eq([3, 2 * 2800 + 1900])
    end
  end

  context "when SUBSCRIPTION_IDS does not list the subscription" do
    let(:env) { super().merge("SUBSCRIPTION_IDS" => SecureRandom.uuid) }

    it "leaves the row" do
      expect { expect(run_task).to include("nothing to repair") }.not_to change { daily_usage.reload.attributes }
    end
  end

  context "when a row cannot be computed" do
    before { allow(Invoices::CustomerUsageService).to receive(:call).and_raise(ActiveRecord::StatementInvalid, "timeout") }

    it "lists the error and fails at the end" do
      expect { run_task }.to raise_error(SystemExit).and output(/could not be repaired/).to_stderr
      expect(seats_usage(daily_usage.reload.usage)).to eq([4, 10300])
    end
  end

  context "when the diff of a row cannot be computed" do
    let(:env) { super().except("DRY_RUN") }

    before { allow(DailyUsages::ComputeDiffService).to receive(:call!).and_raise(ActiveRecord::StatementInvalid, "timeout") }

    it "lists the error in the dry run" do
      expect { run_task }.to raise_error(SystemExit).and output(/could not be repaired/).to_stderr
    end
  end

  [["ORGANIZATION_ID", "", /Missing ORGANIZATION_ID/], ["FROM_DATE", "", /Missing FROM_DATE/], ["FROM_DATE", "soon", /Invalid FROM_DATE/]].each do |name, value, message|
    context "when #{name} is #{value.inspect}" do
      let(:env) { super().merge(name => value) }

      it "aborts" do
        expect { run_task }.to raise_error(SystemExit).and output(message).to_stderr
      end
    end
  end
end
