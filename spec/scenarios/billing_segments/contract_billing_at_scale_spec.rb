# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Annual billing for a contract with daily catalog prices" do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let(:billing_entity) { create(:billing_entity, organization:, timezone: "UTC", invoice_grace_period: 0) }
  let(:customer) { create(:customer, organization:, billing_entity:, timezone: "UTC", currency: "USD") }
  let(:catalog_plan) { create(:catalog_plan, organization:, currency: "USD") }
  let(:contract) { organization.contracts.find_by!(external_id: "daily-prices") }
  let(:starts_on) { Date.new(2027, 1, 1) }
  let(:ends_on) { Date.new(2028, 1, 1) }
  let(:operations) { customer.billing_operations.where(organization:) }
  let(:card_ids_by_catalog_id) { contract.applied_rate_cards.pluck(:rate_card_id, :id).to_h }
  let(:rates_by_month) do
    organization.rate_card_rates.pluck(:rate_card_id, :id, :effective_from)
      .group_by { |_, _, effective_from| effective_from.to_date.beginning_of_month }
  end

  around do |example|
    travel_to(starts_on.to_time(:utc) - 1.day)
    example.run
  ensure
    travel_back
  end

  before do
    stub_pdf_generation
    measure_billing_work("catalog_fixture") do
      customer
      30.times do
        product = create(:product, :fixed, organization:)
        rate_card = create(:rate_card, organization:, product:, currency: "USD", billing_timing: "arrears", proration: true)
        base_rate = create(:rate_card_rate, organization:, rate_card:, effective_from: starts_on.to_time(:utc),
          rate_properties: monthly_price(starts_on))
        create(:plan_rate_card, organization:, catalog_plan:, rate_card:, units: 1)

        attributes = base_rate.attributes.except("id")
        rows = (starts_on.next_day...ends_on).map do |day|
          attributes.merge("code" => "daily-#{day}", "effective_from" => day.to_time(:utc),
            "rate_properties" => monthly_price(day))
        end
        # These synthetic revisions copy a validated monthly rate without 10,920 individual saves.
        RateCardRate.insert_all!(rows, returning: false) # rubocop:disable Rails/SkipsModelValidations
      end
    end
  end

  it "invoices every daily window once and continues its monthly clock" do
    expect(organization.rate_card_rates.group(:rate_card_id).count.values.tally).to eq(365 => 30)

    measure_billing_work("contract_create") { create_contract }
    expect(response).to have_http_status(:ok)
    expect(contract).to be_pending
    expect(contract.applied_rate_cards.pluck(:billing_scope).tally).to eq("cycle" => 30)

    travel_to(starts_on.to_time(:utc) + 5.minutes)
    activations = measure_billing_work("contract_activate") { activate_contract }
    expect(activations).to eq(1)
    expect(contract.reload).to be_active
    expect(operations).to be_empty
    expect(customer.invoices).to be_empty
    expect(contract.applied_rate_cards.pluck(:next_billing_at).tally).to eq(starts_on.next_month.to_time(:utc) => 30)

    12.times do |index|
      month = starts_on.next_month(index)
      billing_at = month.next_month.to_time(:utc)
      travel_to(billing_at + 5.minutes)

      performed = measure_billing_work("monthly_billing_#{month.strftime("%Y-%m")}") do
        Clock::ScheduleBillingOperationsJob.perform_now
        [perform_enqueued_jobs(only: BillingOperations::ScheduleJob), perform_enqueued_jobs(only: BillingOperations::ProcessJob)]
      end
      expect(performed).to eq([1, 1]), "expected one schedule and one process job for #{month}"
      expect(enqueued_jobs(only: [BillingOperations::ScheduleJob, BillingOperations::ProcessJob])).to be_empty

      expect_monthly_billing(month, billing_at)
    end

    expect(operations.count).to eq(360)
    expect(operations.completed.count).to eq(360)
    expect(customer.invoices.count).to eq(12)
    expect(organization.fees.where(contract:).count).to eq(10_950)
    expect(contract.applied_rate_cards.pluck(:next_billing_at).tally).to eq(Time.utc(2028, 2, 1) => 30)
  end

  context "with two workers processing the first monthly cycle", transaction: false do
    it "persists one invoice and all 930 daily fees exactly once, including on replay" do
      expect(organization.rate_card_rates.group(:rate_card_id).count.values.tally).to eq(365 => 30)
      create_contract
      expect(response).to have_http_status(:ok)
      expect(contract).to be_pending

      travel_to(starts_on.to_time(:utc) + 5.minutes)
      expect(activate_contract).to eq(1)
      expect(contract.reload).to be_active
      expect(operations).to be_empty

      billing_at = starts_on.next_month.to_time(:utc)
      travel_to(billing_at + 5.minutes)
      Clock::ScheduleBillingOperationsJob.perform_now
      expect(perform_enqueued_jobs(only: BillingOperations::ScheduleJob)).to eq(1)
      expect(operations.pending.count).to eq(30)
      expect(customer.invoices).to be_empty

      process_in_two_workers
      # The ordinary queued delivery remains, and a competing worker may enqueue a lock retry.
      # Drain both only after the workers have joined.
      perform_enqueued_jobs(only: BillingOperations::ProcessJob)
      expect(enqueued_jobs(only: [BillingOperations::ProcessJob])).to be_empty

      expect(operations.count).to eq(30)
      expect(operations.completed.count).to eq(30)
      expect(customer.invoices.count).to eq(1)
      expect(organization.fees.where(contract:).count).to eq(930)
      expect_monthly_billing(starts_on, billing_at)

      expect {
        Clock::ScheduleBillingOperationsJob.perform_now
        BillingOperations::ProcessJob.perform_now(customer.id)
      }.not_to change { billing_snapshot }
      expect(enqueued_jobs(only: [BillingOperations::ScheduleJob, BillingOperations::ProcessJob])).to be_empty
    end

    def process_in_two_workers
      customer_id = customer.id
      ready = Queue.new
      start = Queue.new
      threads = Array.new(2) do
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do |connection|
            ready << connection.object_id
            start.pop
            BillingOperations::ProcessJob.perform_now(customer_id)
          end
        end
      end

      Timeout.timeout(60) do
        expect(Array.new(2) { ready.pop }.uniq.size).to eq(2)
        2.times { start << true }
        threads.each(&:value)
      end
    ensure
      threads&.each { |thread| thread.kill.join(1) if thread.alive? }
    end

    def billing_snapshot
      [
        customer.invoices.order(:id).pluck(:id, :status, :total_amount_cents),
        operations.order(:id).pluck(:id, :coverage_started_at, :coverage_ended_at, :processed_at, :invoice_id),
        organization.fees.where(contract:).order(:id).pluck(
          :id, :contract_rate_card_id, :rate_card_rate_id, :invoice_id, :amount_cents, :precise_amount_cents, :properties
        ),
        contract.applied_rate_cards.order(:id).pluck(:id, :next_billing_at)
      ]
    end
  end

  def create_contract
    api_call(perform_jobs: false) do
      post_with_token(organization, "/api/v2/contracts", {contract: {
        code: "daily-prices", external_id: "daily-prices", external_customer_id: customer.external_id,
        plan_code: catalog_plan.code, started_at: starts_on.to_time(:utc).iso8601, consolidate_invoice: true
      }})
    end
  end

  def activate_contract
    Clock::ActivateContractsJob.perform_now
    perform_enqueued_jobs(only: Contracts::ActivateJob)
  end

  def monthly_price(day)
    # One day of the monthly price yields day-of-year cents for one unit.
    {"amount" => (day.end_of_month.day * day.yday / 100.to_d).to_s("F")}
  end

  def expect_monthly_billing(month, billing_at)
    invoice = customer.invoices.where(issuing_date: month.next_month).sole
    # Every card has one fee per day, in cents equal to that day's ordinal in the year.
    monthly_total = 30 * (month...month.next_month).sum(&:yday)
    expect(invoice).to have_attributes(invoice_type: "contract", status: "finalized", currency: "USD",
      fees_amount_cents: monthly_total, taxes_amount_cents: 0, total_amount_cents: monthly_total)

    cycle_started_at = month.to_time(:utc)
    monthly_operations = operations.where(billing_at:).order(:contract_rate_card_id).pluck(
      :contract_rate_card_id, :action_type, :reason, :target_cycle_started_at, :coverage_started_at, :coverage_ended_at,
      :processed_at, :cancelled_at, :invoice_id
    )
    expect(monthly_operations).to eq(card_ids_by_catalog_id.values.sort.map do |id|
      [id, "close_fixed_arrears", "periodic_continuation", cycle_started_at, cycle_started_at, billing_at, Time.current, nil, invoice.id]
    end)

    fees = invoice.fees.order(:contract_rate_card_id, :rate_card_rate_id).pluck(
      :contract_rate_card_id, :rate_card_rate_id, :contract_id, :fee_type, :units, :amount_cents, :precise_amount_cents, :properties
    ).map do |*fields, properties|
      fields + properties.values_at("from_datetime", "to_datetime")
    end
    expect(fees).to eq(expected_fees(month))
    expect(contract.applied_rate_cards.pluck(:next_billing_at).tally).to eq(month.next_month(2).to_time(:utc) => 30)
  end

  def expected_fees(month)
    days_in_month = month.end_of_month.day
    # Planned segments store 1 day / days in month to 10 decimal places before pricing.
    stored_ratio = (1.to_d / days_in_month).round(10)
    rates_by_month.fetch(month).map do |catalog_id, rate_id, day_start|
      cents = day_start.yday
      precise_cents = stored_ratio * days_in_month * cents
      [card_ids_by_catalog_id.fetch(catalog_id), rate_id, contract.id, "product", 1, cents, precise_cents,
        day_start.utc.iso8601(6), BillingSegment.inclusive_end(day_start + 1.day).utc.iso8601(6)]
    end.sort_by { |row| row.first(2) }
  end

  def measure_billing_work(label)
    directory = ENV["CONTRACT_PROFILE_DIR"].presence unless label == "catalog_fixture"
    return billing_work_metrics(label) { yield } unless directory

    require "vernier"
    FileUtils.mkdir_p(directory)
    result = nil
    profile = Vernier.profile(interval: 1_000, allocation_interval: 0, metadata: {workload: label}) do
      result = billing_work_metrics(label) { yield }
    end
    profile.write(out: File.join(directory, "#{label}.json"))
    result
  end

  def billing_work_metrics(label)
    return yield unless ENV["PROFILE_CONTRACT_BILLING"] == "1"

    sql_ms = 0
    queries = Hash.new(0)
    jobs = Hash.new { |hash, name| hash[name] = {calls: 0, seconds: 0} }
    job_subscriber = lambda do |_name, start, finish, _id, payload|
      job = jobs[payload.fetch(:job).class.name]
      job[:calls] += 1
      job[:seconds] += finish - start
    end
    subscriber = lambda do |_name, start, finish, _id, payload|
      next if payload[:cached] || %w[SCHEMA TRANSACTION].include?(payload[:name])

      sql = payload.fetch(:sql)
      table = sql[/(?:FROM |INTO |UPDATE )"([^"]+)"/, 1]
      queries[[sql[/\A\w+/], table].compact.join(" ")] += 1
      sql_ms += (finish - start) * 1_000
    end
    gc_keys = %i[total_allocated_objects minor_gc_count major_gc_count]
    before = GC.stat
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = ActiveSupport::Notifications.subscribed(job_subscriber, "perform.active_job", monotonic: true) do
      ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record", monotonic: true) { yield }
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    after = GC.stat
    gc_delta = gc_keys.index_with { |key| after.fetch(key) - before.fetch(key) }
    warn "#{label}: #{elapsed.round(3)}s, #{queries.values.sum} SQL statements (#{sql_ms.round}ms), #{gc_delta}"
    warn "#{label}: top SQL counts #{queries.sort_by { |query, count| [-count, query] }.first(8).to_h}"
    fee_sql = %w[fees fees_taxes].index_with do |table|
      %w[SELECT INSERT UPDATE DELETE].index_with { |verb| queries["#{verb} #{table}"] }
    end
    warn "#{label}: fee SQL #{fee_sql.to_json}"
    warn "#{label}: job wall #{jobs.to_json}, organization SELECTs #{queries["SELECT organizations"]}"
    result
  end
end
