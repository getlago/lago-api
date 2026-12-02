# frozen_string_literal: true

require "rails_helper"

describe "Activate a 300-card contract through API v2" do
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

  let(:catalog_rates) do
    Array.new(300) do |index|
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
    catalog_rates.each_slice(10) do |rates|
      rows = rates.flat_map do |rate|
        attributes = rate.attributes.except("id")
        # Older and future prices keep the same cadence and leave the first billed period intact.
        (-149..150).reject(&:zero?).map do |offset|
          days = offset.positive? ? offset + 90 : offset
          attributes.merge("code" => "revision-#{offset}", "effective_from" => rate.effective_from + days.days)
        end
      end
      # The synthetic revisions copy validated base rows without 90,000 model saves.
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

  it "materializes and starts immediately with one schedule and clock reset per card" do
    expect_catalog_size
    travel_to(started_at + 5.minutes)

    expect_planning_work("immediate create", cards: 300, catalog_batches: 7, new_cards: 300) { create_contract }
    expect(json[:contract][:status]).to eq("active")
    expect_initial_billing
  end

  it "waits for the start tick, then activates once even if the activation job retries" do
    expect_catalog_size
    expect_planning_work("pending create", cards: 300, catalog_batches: 1, new_cards: 300) { create_contract }
    expect(json[:contract][:status]).to eq("pending")
    expect(operations).to be_empty
    expect(contract.applied_rate_cards.pluck(:next_billing_at).tally).to eq(started_at => 150, first_month_end => 150)
    expect { Clock::ActivateContractsJob.perform_now }.not_to have_enqueued_job(Contracts::ActivateJob)
    expect(BillingOperations::ProcessJob).not_to have_been_enqueued

    travel_to(started_at + 5.minutes)
    expect_planning_work("scheduled activation", cards: 300, catalog_batches: 6) do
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
    expect_planning_work("update and activate", cards: 300, catalog_batches: 6, customer_loads: 4) do
      api_call(perform_jobs: false) do
        put_with_token(organization, "/api/v2/contracts/large-contract", {contract_code: "initial", contract: {started_at: started_at.iso8601}})
      end
    end
    expect(json[:contract][:status]).to eq("active")

    start_day = Date.new(2027, 1, 1)
    cards = contract.applied_rate_cards
    expect(cards.pluck(:effective_date, :billing_anchor_date).tally).to eq([start_day, start_day] => 300)
    terms = ContractRateCardTerm.where(organization:, contract_rate_card_id: cards.select(:id))
    expect(terms.pluck(:effective_date, :units).tally).to eq([start_day, BigDecimal("5")] => 300)
    expect_initial_billing
  end

  def expect_catalog_size
    expect(RateCardRate.where(organization:).group(:rate_card_id).count.values.tally).to eq(300 => 300)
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
    expect(advance_cards.map(&:next_billing_at).tally).to eq(started_at => 150)
    expect(arrears_cards.pluck(:next_billing_at).tally).to eq(first_month_end => 150)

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
    expect(BillingOperations::ProcessJob).to have_been_enqueued.with(customer.id).once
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
    profile_directory = ENV["CONTRACT_PROFILE_DIR"]
    if profile_directory
      require "vernier"
      FileUtils.mkdir_p(profile_directory)
    end
    profile = nil
    gc_before = GC.stat
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
      ActiveSupport::Notifications.subscribed(record_instantiation, "instantiation.active_record") do
        action = -> { ActiveRecord::Base.uncached { yield } }
        if profile_directory
          profile = Vernier.profile(interval: 1_000, allocation_interval: 0, metadata: {workload: label}) { action.call }
        else
          action.call
        end
      end
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    gc_after = GC.stat
    profile&.write(out: File.join(profile_directory, "#{label.tr(" ", "_")}.json"))
    counts = %i[schedules resets].index_with { |name| work[name] - before[name] }
    queries_by_table = query_table_counts(queries)
    if ENV["PROFILE_CONTRACT_ACTIVATION"] == "1"
      warn "#{label}: #{counts}, #{elapsed.round(3)}s, #{queries.values.sum} SQL statements"
      warn "#{label}: #{gc_after[:total_allocated_objects] - gc_before[:total_allocated_objects]} allocated objects, " \
        "#{gc_after[:count] - gc_before[:count]} GC cycles, profiled=#{!profile.nil?}"
      warn "#{label}: #{rate_loads.sum} hydrated rates in batches #{rate_loads.inspect}"
      warn queries_by_table.sort_by { |key, count| [-count, key] }.to_h.inspect
      queries.select { |_, count| count > 1 }.sort_by { |sql, count| [-count, sql] }.each do |sql, count|
        warn "#{count}x #{sql.sub(/\ASELECT "[^"]+"\..*? FROM /, "SELECT … FROM ")}"
      end
    end

    expect(counts).to eq(schedules: cards, resets: cards), label
    identity_checks = queries.sum { |sql, count| sql.start_with?('SELECT 1 AS one FROM "contract_rate_cards"') ? count : 0 }
    expect(identity_checks).to eq(new_cards), "#{label}: #{identity_checks} contract card identity checks"
    rate_batches = cards.zero? ? 0 : 6
    expect(rate_loads.sum).to eq(cards * 300), "#{label}: hydrated rate rows"
    expect(rate_loads.max || 0).to be <= 15_000, "#{label}: largest rate batch"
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

    # One earliest-pending lookup and one latest-completed lookup for each of the
    # three actions (fixed advance, fixed arrears and metered arrears).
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
