# frozen_string_literal: true

require "rails_helper"

describe "Activate a multi-card contract through API v2" do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let(:billing_entity) { create(:billing_entity, organization:, timezone: "America/New_York") }
  let(:customer) { create(:customer, organization:, billing_entity:) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:started_at) { Time.utc(2027, 1, 1, 5) }
  let(:first_week_end) { Time.utc(2027, 1, 8, 5) }
  let(:first_month_end) { Time.utc(2027, 2, 1, 5) }
  let(:contract) { organization.contracts.find_by!(external_id: "large-contract") }
  let(:operations) { BillingOperation.where(organization:, customer:) }
  let(:work) { Hash.new(0) }
  let(:card_count) { 51 }
  let(:price_count) { 30 }
  let(:advance_count) { (card_count + 1) / 2 }
  let(:arrears_count) { card_count / 2 }
  let(:activation_batches) { (card_count + 49) / 50 }

  let(:catalog_rates) do
    Array.new(card_count) do |index|
      timing = index.even? ? "advance" : "arrears"
      product = (index % 4 == 3) ? create(:product, organization:) : create(:product, :fixed, organization:)
      rate_card = create(:rate_card, organization:, product:, billing_timing: timing)
      rate = create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 12, 1))
      plan_rate_card = create(:plan_rate_card, organization:, catalog_plan:, rate_card:, units: 5)
      override = create(:rate_override, organization:, billing_interval_count: 1, billing_interval_unit: rate_card.advance? ? "week" : "month")
      create(:rate_phase, organization:, plan_rate_card:, position: 1, billing_interval_cycle_count: 1, rate_override: override)
      create(:rate_phase, organization:, plan_rate_card:, position: 2)
      rate
    end
  end

  around do |example|
    travel_to(started_at - 1.day)
    example.run
  ensure
    travel_back
  end

  before do
    customer
    catalog_rates
    older_price_count = (price_count - 1) / 2
    future_price_count = price_count / 2
    catalog_rates.each_slice(10) do |rates|
      rows = rates.flat_map do |rate|
        attributes = rate.attributes.except("id")
        # Older and future prices keep the same cadence and leave the first billed period intact.
        (-older_price_count..future_price_count).reject(&:zero?).map do |offset|
          days = offset.positive? ? offset + 90 : offset
          attributes.merge("code" => "revision-#{offset}", "effective_from" => rate.effective_from + days.days)
        end
      end
      # The synthetic revisions copy validated base rows without individual model saves.
      RateCardRate.insert_all!(rows, returning: false) # rubocop:disable Rails/SkipsModelValidations
    end

    allow(Billing::RateCards::Schedule).to receive(:new).and_wrap_original do |original, **arguments|
      work[:schedules] += 1
      original.call(**arguments)
    end
    allow(ContractRateCards::ResetBillingClockService).to receive(:call!).and_wrap_original do |original, **arguments|
      work[:resets] += 1
      original.call(**arguments)
    end
  end

  shared_examples "contract activation" do
    it "materializes and starts immediately with one schedule and clock reset per card" do
      expect_catalog_size
      travel_to(started_at + 5.minutes)

      expect_planning_work("immediate create", cards: card_count, catalog_batches: activation_batches + 1, new_cards: card_count) { create_contract }
      expect(json[:contract][:status]).to eq("active")
      expect_initial_billing
    end

    it "waits for the start tick, then activates once even if the activation job retries" do
      expect_catalog_size
      expect_planning_work("pending create", cards: card_count, catalog_batches: 1, new_cards: card_count) { create_contract }
      expect(json[:contract][:status]).to eq("pending")
      expect(operations).to be_empty
      expect(contract.applied_rate_cards.pluck(:next_billing_at).tally).to eq(started_at => advance_count, first_month_end => arrears_count)
      expect { Clock::ActivateContractsJob.perform_now }.not_to have_enqueued_job(Contracts::ActivateJob)
      expect(BillingOperations::ScheduleJob).not_to have_been_enqueued

      travel_to(started_at + 5.minutes)
      expect_planning_work("scheduled activation", cards: card_count, catalog_batches: activation_batches) do
        perform_enqueued_jobs(only: Contracts::ActivateJob) { Clock::ActivateContractsJob.perform_now }
      end
      expect(contract.reload).to be_active
      expect_initial_billing

      expect_planning_work("activation retry", cards: 0, catalog_batches: 0) { Contracts::ActivateJob.perform_now(contract) }
      expect_initial_billing
    end

    it "re-seeds the terms and activates once when an update brings the start forward" do
      expect_catalog_size
      create_contract(start: started_at + 1.day)
      expect(json[:contract][:status]).to eq("pending")
      expect(operations).to be_empty

      travel_to(started_at + 5.minutes)
      expect_planning_work("update and activate", cards: card_count, catalog_batches: activation_batches, customer_loads: 4) do
        api_call(perform_jobs: false) do
          put_with_token(organization, "/api/v2/contracts/large-contract", {contract_code: "initial", contract: {started_at: started_at.iso8601}})
        end
      end
      expect(json[:contract][:status]).to eq("active")

      start_day = Date.new(2027, 1, 1)
      cards = contract.applied_rate_cards
      expect(cards.pluck(:effective_date, :billing_anchor_date).tally).to eq([start_day, start_day] => card_count)
      terms = ContractRateCardTerm.where(organization:, contract_rate_card_id: cards.select(:id))
      expect(terms.pluck(:effective_date, :units).tally).to eq([start_day, BigDecimal("5")] => card_count)
      expect_initial_billing
    end
  end

  include_examples "contract activation"

  context "when the contract is created three months after its start" do
    let(:activated_at) { started_at + 3.months + 5.minutes }

    it "saves one operation per card in the request and leaves the later cycles to the schedule job" do
      expect_catalog_size
      travel_to(activated_at)

      expect_planning_work("backdated create", cards: card_count, catalog_batches: activation_batches + 1, new_cards: card_count) { create_contract }
      expect(json[:contract][:status]).to eq("active")
      # Advance cards first bill on Jan 1, arrears cards at the end of the first month.
      expect(operations.group(:reason, :billing_at).count).to eq(
        ["contract_activation", started_at] => advance_count, ["contract_activation", first_month_end] => arrears_count
      )
      expect(BillingOperations::ScheduleJob).to have_been_enqueued.with(customer.id).once
      expect(BillingOperations::ProcessJob).not_to have_been_enqueued

      perform_enqueued_jobs(only: BillingOperations::ScheduleJob)

      advance_ids = catalog_rates.select { |rate| rate.rate_card.advance? }.map(&:rate_card_id)
      advance_card_ids = contract.applied_rate_cards.where(rate_card_id: advance_ids).ids
      # Billing days are midnights in New York: 05:00 UTC, 04:00 UTC from March 14 (DST).
      # Advance cards bill each cycle at its start: the first-phase week (Jan 1), then monthly
      # cycles from its end (Jan 8, Feb 8, Mar 8); Apr 8 is after the request.
      advance_billing = [started_at, first_week_end, Time.utc(2027, 2, 8, 5), Time.utc(2027, 3, 8, 5)]
      # Arrears cards bill each closed month at its end (Feb 1, Mar 1, Apr 1 at 04:00 UTC,
      # before the 05:05 UTC request); the April cycle is still open.
      arrears_billing = [first_month_end, Time.utc(2027, 3, 1, 5), Time.utc(2027, 4, 1, 4)]
      reasons = ->(count) { ["contract_activation"] + ["periodic_continuation"] * (count - 1) }

      # 26 advance cards * 4 + 25 arrears cards * 3 = 179 operations after the schedule job.
      expect(operations.count).to eq(advance_count * advance_billing.size + arrears_count * arrears_billing.size)
      saved = operations.order(:billing_at).pluck(:contract_rate_card_id, :billing_at, :reason)
        .group_by(&:first).transform_values { |rows| rows.map { |row| row.drop(1) } }
      expect(saved).to eq(contract.applied_rate_cards.ids.index_with do |card_id|
        billing = advance_card_ids.include?(card_id) ? advance_billing : arrears_billing
        billing.zip(reasons.call(billing.size))
      end)
      expect(BillingOperations::ProcessJob).to have_been_enqueued.with(customer.id).once
      expect(customer.invoices).to be_empty
    end
  end

  context "with full-scale fixtures", :billing_scale do
    let(:card_count) { 300 }
    let(:price_count) { 300 }

    include_examples "contract activation"
  end

  def expect_catalog_size
    expect(RateCardRate.where(organization:).group(:rate_card_id).count.values.tally).to eq(price_count => card_count)
  end

  def create_contract(start: started_at)
    api_call(perform_jobs: false) do
      post_with_token(organization, "/api/v2/contracts", {contract: {
        external_id: "large-contract", code: "initial", external_customer_id: customer.external_id,
        plan_code: catalog_plan.code, started_at: start.iso8601
      }})
    end
  end

  def expect_initial_billing
    rates_by_card = catalog_rates.index_by(&:rate_card_id)
    advance_ids = catalog_rates.select { |rate| rate.rate_card.advance? }.map(&:rate_card_id)
    advance_cards = contract.applied_rate_cards.where(rate_card_id: advance_ids).preload(:rate_phases)
    arrears_cards = contract.applied_rate_cards.where.not(rate_card_id: advance_ids)
    expect(advance_cards.map(&:next_billing_at).tally).to eq(started_at => advance_count)
    expect(arrears_cards.pluck(:next_billing_at).tally).to eq(first_month_end => arrears_count)

    saved_operations = operations.preload(:segments).to_a
    expect(saved_operations.map(&:contract_rate_card_id)).to match_array(advance_cards.map(&:id))
    expect(saved_operations.map do |operation|
      [operation.action_type, operation.reason, operation.billing_at, operation.target_cycle_started_at,
        operation.coverage_started_at, operation.coverage_ended_at, operation.processed_at]
    end.uniq).to eq([["renew_fixed_advance", "contract_activation", started_at, started_at, started_at, first_week_end, nil]])

    expected_segments = advance_cards.map do |card|
      [card.id, 0, rates_by_card.fetch(card.rate_card_id).id, card.rate_phases.first.rate_override_id, started_at, first_week_end, 1]
    end
    expect(saved_operations.flat_map do |operation|
      operation.segments.map do |segment|
        [operation.contract_rate_card_id, segment.position, segment.rate_card_rate_id, segment.rate_override_id,
          segment.started_at, segment.ended_at, segment.proration_ratio]
      end
    end).to match_array(expected_segments)
    expect(BillingOperations::ScheduleJob).to have_been_enqueued.with(customer.id).once
    expect(customer.invoices).to be_empty
  end

  def expect_planning_work(label, cards:, catalog_batches:, customer_loads: 2, new_cards: 0)
    before = work.dup
    queries = Hash.new(0)
    rate_loads = []
    subscriber = lambda do |_name, _start, _finish, _id, payload|
      next if payload[:cached] || %w[SCHEMA TRANSACTION].include?(payload[:name])

      sql = payload[:sql].squish
      queries[sql.gsub(/\$\d+(?:, \$\d+)*/, "$?")] += 1
    end
    record_instantiation = lambda do |_name, _start, _finish, _id, payload|
      rate_loads << payload[:record_count] if payload[:class_name] == "RateCardRate"
    end
    ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
      ActiveSupport::Notifications.subscribed(record_instantiation, "instantiation.active_record") do
        ActiveRecord::Base.uncached { yield }
      end
    end
    counts = %i[schedules resets].index_with { |name| work[name] - before[name] }
    queries_by_table = query_table_counts(queries)

    expect(counts).to eq(schedules: cards, resets: cards), label
    identity_checks = queries.sum { |sql, count| sql.start_with?('SELECT 1 AS one FROM "contract_rate_cards"') ? count : 0 }
    expect(identity_checks).to eq(new_cards), "#{label}: #{identity_checks} contract card identity checks"
    rate_batches = cards.zero? ? 0 : activation_batches
    expect(rate_loads.sum).to eq(cards * price_count), "#{label}: hydrated rate rows"
    expect(rate_loads.max || 0).to be <= [50, cards].min * price_count, "#{label}: largest rate batch"
    expect(queries_by_table["SELECT rate_card_rates"]).to be <= rate_batches, "#{label}: SELECT rate_card_rates"
    %w[rate_cards products billable_metrics].each do |table|
      expect(queries_by_table["SELECT #{table}"]).to be <= catalog_batches, "#{label}: SELECT #{table}"
    end
    %w[customers billing_entities].each do |table|
      expect(queries_by_table["SELECT #{table}"]).to be <= customer_loads, "#{label}: SELECT #{table}"
    end
    # Organization reads include request authentication or activation notifications,
    # but must not repeat for each copied override or saved operation.
    expect(queries_by_table["SELECT organizations"]).to be <= 2 * catalog_batches,
      "#{label}: #{queries_by_table["SELECT organizations"]} organization loads"

    phase_loads = queries.sum { |sql, count| sql.start_with?('SELECT "rate_phases".') ? count : 0 }
    expect(phase_loads).to be <= rate_batches + 1, "#{label}: #{phase_loads} phase loads (excluding uniqueness checks)"
    expect(queries_by_table["SELECT rate_overrides"]).to be <= rate_batches + 1, "#{label}: SELECT rate_overrides"

    term_loads = queries.sum { |sql, count| sql.start_with?('SELECT "contract_rate_cards_terms".') ? count : 0 }
    expect(term_loads).to be <= 2 * rate_batches, "#{label}: #{term_loads} term loads (excluding uniqueness checks)"

    # One earliest-pending lookup per batch and up to one latest-completed lookup
    # for each of the three actions (fixed advance, fixed arrears and metered arrears).
    history_loads = queries_by_table["SELECT billing_operations"]
    expect(history_loads).to be <= 4 * rate_batches, "#{label}: #{history_loads} operation history loads"
  end

  def query_table_counts(queries)
    queries.each_with_object(Hash.new(0)) do |(sql, count), tables|
      verb = sql[/\A\w+/]
      table = sql[/(?:FROM |INTO |UPDATE )"([^"]+)"/, 1]
      tables[[verb, table].compact.join(" ")] += count
    end
  end
end
