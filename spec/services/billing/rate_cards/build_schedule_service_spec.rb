# frozen_string_literal: true

require "rails_helper"

RSpec.describe Billing::RateCards::BuildScheduleService do
  subject(:result) { described_class.call(contract_rate_card:) }

  let(:organization) { create(:organization) }
  let(:billing_scope) { "cycle" }
  let(:contract_rate_card) do
    create(
      :contract_rate_card,
      organization:, contract:, rate_card:, billing_scope:,
      billing_anchor_date: Date.new(2026, 1, 1),
      effective_date: Date.new(2026, 1, 15)
    )
  end
  let(:customer) { create(:customer, organization:, timezone:) }
  let(:timezone) { "UTC" }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:contract) do
    create(:contract, organization:, customer:, catalog_plan:, started_at: Time.utc(2026, 1, 1), ended_at:, terminated_at:)
  end
  let(:rate_card) { create(:rate_card, organization:) }
  let(:ended_at) { nil }
  let(:terminated_at) { nil }

  def due_obligations(schedule, by:)
    obligations = []
    obligation = schedule.next_obligation(from: contract_rate_card.effective_date_in_billing_timezone)
    while obligation && obligation.billing_at <= by
      obligations << obligation
      obligation = schedule.next_obligation(from: obligation.segments.last.ended_at)
    end
    obligations
  end

  def due_segments(schedule, by:)
    due_obligations(schedule, by:).flat_map(&:segments)
  end

  before do
    create(
      :rate_card_rate,
      organization:, rate_card:,
      effective_from: Time.utc(2025, 1, 1),
      billing_interval_count: 1,
      billing_interval_unit: "month"
    )
  end

  context "with a recurring metric" do
    let(:billable_metric) { create(:sum_billable_metric, :recurring, organization:) }
    let(:product) { create(:product, organization:, billable_metric:) }
    let(:rate_card) { create(:rate_card, organization:, product:) }

    it "builds a schedule whose obligations have the rate card's recurring metric" do
      expect(result).to be_success
      expect(result.schedule).to be_a(Billing::RateCards::Schedule)
      expect(result.schedule.obligation_at(Time.utc(2026, 1, 15)))
        .to have_attributes(billable_metric: be(billable_metric))
    end
  end

  context "with multiple rates in the first cycle" do
    before { create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 20)) }

    it "uses the same rates without requerying a loaded association, regardless of input order" do
      contract_rate_card
      rate_card.rates.reload
      rate_card.rates.target.sort_by!(&:effective_from).reverse!
      earlier_rate, later_rate = rate_card.rates.target.reverse
      queries = []
      subscriber = ->(_name, _start, _finish, _id, payload) {
        queries << payload[:sql] if payload[:sql].match?(/SELECT .*rate_card_rates/i)
      }
      loaded = ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
        described_class.call!(contract_rate_card:).schedule
      end
      expect(queries.size).to eq(0)

      rate_card.rates.reset
      unloaded = ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
        described_class.call!(contract_rate_card:).schedule
      end
      expect(queries.size).to eq(1)
      loaded_obligation = loaded.obligation_at(Time.utc(2026, 1, 15))
      unloaded_obligation = unloaded.obligation_at(Time.utc(2026, 1, 15))
      expect(loaded_obligation.billing_at).to eq(unloaded_obligation.billing_at)
      expect([loaded_obligation.cycle.index, loaded_obligation.cycle.started_at, loaded_obligation.cycle.ended_at])
        .to eq([unloaded_obligation.cycle.index, unloaded_obligation.cycle.started_at, unloaded_obligation.cycle.ended_at])
      expect(loaded_obligation.segments).to all(be_a(Billing::Segments::Slice))
      expect(loaded_obligation.segments.map { [it.started_at, it.ended_at, it.rate.id] })
        .to eq([[Time.utc(2026, 1, 15), Time.utc(2026, 1, 20), earlier_rate.id],
          [Time.utc(2026, 1, 20), Time.utc(2026, 2, 1), later_rate.id]])
      expect(unloaded_obligation.segments.map { [it.started_at, it.ended_at, it.rate.id] })
        .to eq(loaded_obligation.segments.map { [it.started_at, it.ended_at, it.rate.id] })
    end

    it "groups them by cycle by default" do
      obligation = result.schedule.obligation_at(Time.utc(2026, 1, 15))
      expect(obligation.billing_at).to eq(Time.utc(2026, 2, 1))
      expect(obligation.segments.size).to eq(2)
    end

    context "when the attachment bills by segment" do
      let(:billing_scope) { "segment" }

      it "propagates the scope to the schedule" do
        obligation = result.schedule.obligation_at(Time.utc(2026, 1, 15))
        expect(obligation.billing_at).to eq(Time.utc(2026, 1, 20))
        expect(obligation.segments.size).to eq(1)
      end
    end
  end

  it "carries the card's anchor, timing and end onto the schedule" do
    obligation = due_obligations(result.schedule, by: Time.utc(2026, 3, 1)).first
    segment = obligation.segments.first

    expect(result).to be_success
    expect(segment.started_at...segment.ended_at).to eq(Time.utc(2026, 1, 15)...Time.utc(2026, 2, 1))
    expect(obligation.billing_at).to eq(Time.utc(2026, 2, 1))
  end

  # Completed operations record prior billing without changing the card's schedule origin.
  context "when billing operations have already been completed for some cycles" do
    let(:successor) do
      create(:contract_rate_card, organization:, contract:, rate_card:,
        effective_date: Date.new(2026, 7, 1), billing_anchor_date: Date.new(2026, 1, 1))
    end

    before do
      [[Time.utc(2026, 1, 15), Time.utc(2026, 2, 1)],
        [Time.utc(2026, 2, 1), Time.utc(2026, 3, 1)],
        [Time.utc(2026, 3, 1), Time.utc(2026, 4, 1)]].each do |opens_at, closes_at|
        create(:billing_operation, organization:, customer:, contract_rate_card:,
          action_type: "close_fixed_arrears", billing_at: closes_at,
          target_cycle_started_at: opens_at, processed_at: closes_at)
      end
    end

    it "replays every cycle from the card's start" do
      cycles = due_obligations(result.schedule, by: Time.utc(2026, 6, 1)).map(&:cycle)

      expect(cycles.map { [it.index, it.started_at, it.ended_at] }).to eq(
        [[0, Time.utc(2026, 1, 15), Time.utc(2026, 2, 1)],
          [1, Time.utc(2026, 2, 1), Time.utc(2026, 3, 1)],
          [2, Time.utc(2026, 3, 1), Time.utc(2026, 4, 1)],
          [3, Time.utc(2026, 4, 1), Time.utc(2026, 5, 1)],
          [4, Time.utc(2026, 5, 1), Time.utc(2026, 6, 1)]]
      )
    end

    it "does not carry billing history into a separate attachment of the same rate card" do
      contract_rate_card.discard!
      schedule = described_class.call!(contract_rate_card: successor).schedule

      expect(schedule.obligation_at(Time.utc(2026, 7, 1)).cycle.index).to eq(0)
    end
  end

  context "when a completed operation exists for the first cycle" do
    before do
      create(:billing_operation, organization:, customer:, contract_rate_card:,
        action_type: "close_fixed_arrears", billing_at: Time.utc(2026, 2, 1),
        target_cycle_started_at: Time.utc(2026, 1, 15), processed_at: Time.utc(2026, 2, 1))
    end

    it "still replays from the start of the card's effective date" do
      expect(result).to be_success
      expect(result.schedule.obligation_at(Time.utc(2026, 1, 15)).cycle.started_at)
        .to eq(Time.utc(2026, 1, 15))
    end
  end

  context "with a completed operation for the last advance slice" do
    let(:product) { create(:product, :fixed, organization:) }
    let(:rate_card) { create(:rate_card, :advance, organization:, product:, proration: true) }
    let(:later_rate) do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 20))
    end
    let(:billing_operation) do
      create(:billing_operation, organization:, customer:, contract_rate_card:,
        action_type: "renew_fixed_advance", billing_at: Time.utc(2026, 1, 20),
        target_cycle_started_at: Time.utc(2026, 1, 15), processed_at: Time.utc(2026, 1, 20))
    end

    before do
      create(:rate_phase, :contract_level, organization:, contract_rate_card:, code: "intro",
        billing_interval_cycle_count: 1)
      later_rate
      billing_operation
    end

    it "replays the whole cycle when only its last slice was billed" do
      obligations = due_obligations(result.schedule, by: Time.utc(2026, 2, 1))

      expect(later_rate).to be_persisted
      expect(obligations.flat_map { |obligation| obligation.segments.map { [obligation.cycle.index, obligation.cycle.started_at, obligation.cycle.phase.code] } })
        .to eq([[0, Time.utc(2026, 1, 15), "intro"],
          [0, Time.utc(2026, 1, 15), "intro"], [1, Time.utc(2026, 2, 1), nil]])
    end

    it "has no further obligation after the card terminates" do
      contract.update!(ended_at: Time.utc(2026, 1, 20, 12))
      schedule = described_class.call!(contract_rate_card:).schedule

      expect(schedule.next_obligation(from: contract.ended_at)&.billing_at).to be_nil
    end
  end

  # Effective dates are local calendar days, not UTC midnights.
  context "with a customer timezone" do
    let(:timezone) { "Europe/Paris" }

    it "opens the first cycle at the start of the signing day there" do
      cycle = due_obligations(result.schedule, by: Time.utc(2026, 3, 1)).first.cycle

      expect(cycle.started_at).to eq(Time.utc(2026, 1, 14, 23))
    end
  end

  # A card keeps the calendar it was created in, whatever the customer's timezone is now.
  context "when the card stores its billing timezone" do
    let(:contract_rate_card) do
      create(
        :contract_rate_card,
        organization:, contract:, rate_card:, billing_timezone:,
        billing_anchor_date: Date.new(2026, 1, 1),
        effective_date: Date.new(2026, 1, 15)
      )
    end
    let(:billing_timezone) { "UTC" }
    let(:timezone) { "Asia/Tokyo" }

    it "keeps UTC cycles after the customer moved to Asia/Tokyo" do
      first, second = due_obligations(result.schedule, by: Time.utc(2026, 3, 2)).map(&:cycle)

      expect([first.started_at, first.ended_at]).to eq([Time.utc(2026, 1, 15), Time.utc(2026, 2, 1)])
      expect([second.started_at, second.ended_at]).to eq([Time.utc(2026, 2, 1), Time.utc(2026, 3, 1)])
    end

    context "when it was captured in Europe/Paris" do
      let(:billing_timezone) { "Europe/Paris" }
      let(:timezone) { "UTC" }

      # Paris moves from UTC+1 to UTC+2 on 2026-03-29: April opens at 22:00Z, March at 23:00Z.
      it "keeps contiguous Paris-midnight coverage across the DST change" do
        segments = due_segments(result.schedule, by: Time.utc(2026, 5, 2))

        expect(segments.map { [it.started_at, it.ended_at] }).to eq([
          [Time.utc(2026, 1, 14, 23), Time.utc(2026, 1, 31, 23)],
          [Time.utc(2026, 1, 31, 23), Time.utc(2026, 2, 28, 23)],
          [Time.utc(2026, 2, 28, 23), Time.utc(2026, 3, 31, 22)],
          [Time.utc(2026, 3, 31, 22), Time.utc(2026, 4, 30, 22)]
        ])
      end
    end

    context "when a fixed arrears rate changes after midnight in Asia/Tokyo" do
      let(:billing_timezone) { "Asia/Tokyo" }
      let(:rate_card) do
        create(:rate_card, organization:, proration: true, product: create(:product, :fixed, organization:))
      end
      let(:rate_change_at) { Time.utc(2027, 3, 16) }
      let(:new_rate) { create(:rate_card_rate, organization:, rate_card:, effective_from: rate_change_at) }

      before { new_rate }

      it "assigns the change day to the old rate without moving the coverage boundary" do
        obligation = result.schedule.obligation_at(rate_change_at)

        # The split is at 09:00 local; March 1–16 and 17–31 contribute 16 and 15 midnights.
        expect(obligation.segments.map { [it.started_at, it.ended_at, obligation.proration_ratio_for(it)] }).to eq([
          [Time.utc(2027, 2, 28, 15), rate_change_at, 16.fdiv(31)],
          [rate_change_at, Time.utc(2027, 3, 31, 15), 15.fdiv(31)]
        ])
        expect(obligation.segments.first.rate).not_to eq(new_rate)
        expect(obligation.segments.last.rate).to eq(new_rate)
      end
    end

    context "when it is a legacy card without one" do
      let(:billing_timezone) { nil }

      it "follows the customer's current timezone" do
        cycle = due_obligations(result.schedule, by: Time.utc(2026, 3, 1)).first.cycle

        expect([cycle.started_at, cycle.ended_at]).to eq([Time.utc(2026, 1, 14, 15), Time.utc(2026, 1, 31, 15)])
      end
    end
  end

  # The card's effective date and inherited anchor must use the same customer-local day.
  context "when the signing instant falls on a different date where the customer is" do
    let(:timezone) { "America/New_York" }

    let(:contract_rate_card) do
      create(
        :contract_rate_card,
        organization:, contract:, rate_card:,
        billing_anchor_date: contract.effective_billing_anchor_date,
        effective_date: contract.started_at.in_time_zone(timezone).to_date
      )
    end

    let(:contract) do
      create(:contract, organization:, customer:, catalog_plan:, started_at: Time.utc(2026, 1, 15, 2))
    end

    it "derives the anchor in the customer's calendar, not in UTC" do
      expect(contract.effective_billing_anchor_date).to eq(Date.new(2026, 1, 14))
    end

    it "opens a single first cycle, not a one-day stub before the anchor" do
      first = due_obligations(result.schedule, by: Time.utc(2026, 4, 1)).first.cycle

      expect(first.index).to eq(0)
      expect(first.started_at).to eq(Time.utc(2026, 1, 14, 5))
      expect(first.ended_at).to eq(Time.utc(2026, 2, 14, 5))
    end
  end

  # The window is a fact about SERVICE; the price is a decision about BILLING. The schedule
  # closes where service stopped, and the termination day is still paid in full — but by the
  # day-ownership rule, not by stretching the boundary. Stretching it would record a window
  # service never covered, and usage metering reads these boundaries to pick its events.
  context "when the contract has ended" do
    # Prorating, so the day count is visible in the ratio rather than flattened to 1.0. A fixed
    # product, because proration on a usage product needs a recurring metric behind it.
    let(:rate_card) do
      create(:rate_card, organization:, proration: true, product: create(:product, :fixed, organization:))
    end
    let(:ended_at) { Time.utc(2026, 1, 20, 14, 30) }

    def final_obligation = due_obligations(result.schedule, by: Time.utc(2026, 6, 1)).last
    def final_slice = final_obligation.segments.last

    # The card opened Jan 15 and closed part-way through the 20th: six days begun, out of the
    # 31 in the January interval the slice sits in.
    it "closes where service stopped, and still bills that day whole" do
      expect(final_slice.ended_at).to eq(ended_at)
      expect(final_obligation.cycle.calendar.proration_ratio(final_slice.started_at, final_slice.ended_at)).to eq(6.fdiv(31))
    end

    # The one instant where the two readings differ. Service ran for none of the 20th, so the
    # 20th is not billed — 19 days, not 20. Rounding the boundary up to the 21st would charge
    # a day the customer never entered.
    context "when it ended on the first instant of a day" do
      let(:ended_at) { Time.utc(2026, 1, 20) }

      it "bills nothing for the day it ended on" do
        expect(final_slice.ended_at).to eq(ended_at)
        expect(final_obligation.cycle.calendar.proration_ratio(final_slice.started_at, final_slice.ended_at)).to eq(5.fdiv(31))
      end
    end

    # 2026-01-21 02:00 UTC is still the 20th in New York. The boundary is the raw instant
    # either way; what the timezone decides is the day COUNT, and reading it in UTC would
    # bill a day the customer never entered.
    context "when the customer is west of UTC" do
      let(:timezone) { "America/New_York" }
      let(:ended_at) { Time.utc(2026, 1, 21, 2) }

      it "counts the days where the customer is" do
        expect(final_slice.ended_at).to eq(ended_at)
        expect(final_obligation.cycle.calendar.proration_ratio(final_slice.started_at, final_slice.ended_at)).to eq(6.fdiv(31))
      end
    end
  end

  # A termination stops service the way a planned end does: whichever comes first closes it.
  context "when the contract is terminated" do
    let(:rate_card) do
      create(:rate_card, organization:, proration: true, product: create(:product, :fixed, organization:))
    end
    let(:ended_at) { Time.utc(2026, 3, 1) }
    let(:terminated_at) { Time.utc(2026, 1, 20, 14, 30) }

    def final_obligation = due_obligations(result.schedule, by: Time.utc(2026, 6, 1)).last
    def final_slice = final_obligation.segments.last

    it "closes where the termination stopped service" do
      expect(final_slice.ended_at).to eq(terminated_at)
      expect(final_obligation.cycle.calendar.proration_ratio(final_slice.started_at, final_slice.ended_at)).to eq(6.fdiv(31))
    end

    context "when the planned end came first" do
      let(:ended_at) { Time.utc(2026, 1, 20, 14, 30) }
      let(:terminated_at) { Time.utc(2026, 3, 1) }

      it "closes at the planned end" do
        expect(final_slice.ended_at).to eq(ended_at)
      end

      it "carries termination as the continuation date at the actual billing end" do
        expect(final_obligation.billing_at).to eq(ended_at)
        expect(final_obligation.operation_billing_at(after: Time.utc(2026, 1, 15))).to eq(terminated_at)
      end
    end
  end

  context "without a catalog plan" do
    let(:catalog_plan) { nil }

    it "builds a schedule from the card's rates" do
      expect(result).to be_success
      expect(due_segments(result.schedule, by: Time.utc(2026, 2, 1)).sole.rate).to eq(rate_card.rates.sole)
    end
  end

  describe "phases" do
    # No phases at all: the card bills on its own cadence forever, which is one open phase.
    it "gives a card without phases a single open phase" do
      cycles = due_obligations(result.schedule, by: Time.utc(2026, 3, 1)).map(&:cycle)

      expect(cycles.map { it.phase.rate_override }).to eq([nil, nil])
      expect(cycles.map { it.phase.code }).to eq([nil, nil])
    end

    context "with a bounded phase carrying an interval override" do
      let(:rate_override) do
        create(:rate_override, organization:, billing_interval_count: 1, billing_interval_unit: "week")
      end

      before do
        create(
          :rate_phase,
          organization:,
          plan_rate_card: nil,
          contract_rate_card:,
          position: 1,
          code: "weekly_intro",
          billing_interval_cycle_count: 2,
          rate_override:
        )
      end

      # Two weekly cycles, then the card's own monthly cadence takes over: the default phase
      # is appended because every configured phase is bounded.
      it "uses the override cadence and then falls back to the card's" do
        cycles = due_obligations(result.schedule, by: Time.utc(2026, 4, 1)).map(&:cycle)

        expect(cycles.first(2).map { |cycle| [cycle.started_at.to_date.to_s, cycle.phase.code] }).to eq(
          [["2026-01-15", "weekly_intro"], ["2026-01-22", "weekly_intro"]]
        )
        expect(cycles[2].started_at.to_date.to_s).to eq("2026-01-29")
        expect(cycles[2].phase.code).to be_nil
      end

      it "carries the override so the caller can price the cycle with it" do
        expect(due_obligations(result.schedule, by: Time.utc(2026, 2, 1)).first.cycle.phase.rate_override).to eq(rate_override)
      end
    end
  end

  # RateCardRate#normalize_effective_from floors an arrears rate to midnight, so only an
  # advance rate can take effect part-way through the day the card is attached. The cadence
  # has to come from the rate that also prices the first window — Billing::Segments picks
  # that one at the window's start, 00:00 — or the card bills weekly windows at the monthly
  # rate's price.
  context "when a rate takes effect later on the day the card is attached" do
    let(:rate_card) { create(:rate_card, :advance, organization:) }

    before do
      create(
        :rate_card_rate,
        organization:, rate_card:,
        effective_from: Time.utc(2026, 1, 15, 8),
        billing_interval_count: 1,
        billing_interval_unit: "week"
      )
    end

    it "takes the cadence from the rate in force when the window opens" do
      segments = due_obligations(result.schedule, by: Time.utc(2026, 3, 1))
        .select { it.cycle.started_at == Time.utc(2026, 1, 15) }.flat_map(&:segments)

      expect(segments.first.started_at...segments.last.ended_at)
        .to eq(Time.utc(2026, 1, 15)...Time.utc(2026, 2, 1))
    end

    # The later rate is not ignored — it cuts the cycle into two priced windows instead.
    it "bills the change as a segment rather than as a new cadence" do
      segments = due_obligations(result.schedule, by: Time.utc(2026, 3, 1))
        .select { it.cycle.started_at == Time.utc(2026, 1, 15) }.flat_map(&:segments)

      expect(segments.map { |segment| [segment.started_at, segment.ended_at] }).to eq(
        [[Time.utc(2026, 1, 15), Time.utc(2026, 1, 15, 8)],
          [Time.utc(2026, 1, 15, 8), Time.utc(2026, 2, 1)]]
      )
    end
  end

  # QA plan R2: "No rate = no fee is expected behavior, not an error."
  #
  # A card can start before its first rate without anyone doing anything odd: a rate made
  # effective "Jan 1" is stored at 00:00 UTC, and a customer west of Greenwich signing at
  # that instant is still on Dec 31 where they are. The card is not broken — it just has
  # nothing to bill yet.
  context "when the card starts before its first rate" do
    before do
      rate_card.rates.update_all(effective_from: Time.utc(2026, 3, 1)) # rubocop:disable Rails/SkipsModelValidations
    end

    it "still schedules the card, on the cadence the coming rate asks for" do
      obligations = due_obligations(result.schedule, by: Time.utc(2026, 5, 1))

      expect(result).to be_success
      expect(obligations.map { it.cycle.index }).to eq([2, 3])
      expect(obligations.map { it.segments.first.started_at.to_date.to_s }).to eq(%w[2026-03-01 2026-04-01])
    end

    it "bills nothing until the rate lands, then bills normally" do
      expect(due_segments(result.schedule, by: Time.utc(2026, 3, 1))).to be_empty
      obligations = due_obligations(result.schedule, by: Time.utc(2026, 5, 1))

      expect(obligations.map { [it.cycle.index, it.segments.first.started_at.to_date.to_s] })
        .to eq([[2, "2026-03-01"], [3, "2026-04-01"]])
    end
  end

  # The walk is lazy, so a phase carrying a bad cadence used to build a schedule that looked
  # fine and raised on the first question asked of it — past this service's own `success?`,
  # from inside a method that only asks about dates. Contract materialization is the live caller
  # and it guards with `success?`, so the raise escaped it.
  context "when a rate phase overrides the cadence with an impossible one" do
    before do
      # billing_interval_count is nullable with no CHECK behind it, so a legacy row or an
      # update_all reaches the engine with a count no cadence can be built from.
      override = create(:rate_override, organization:, billing_interval_unit: "week")
      override.update_columns(billing_interval_count: 0) # rubocop:disable Rails/SkipsModelValidations
      create(:rate_phase, organization:, plan_rate_card: nil, contract_rate_card:,
        position: 1, code: "broken", billing_interval_cycle_count: 2, rate_override: override)
    end

    it "fails the result rather than raising when the schedule is walked" do
      expect(result).not_to be_success
      expect(result.error.code).to eq("invalid_billing_schedule")
      expect(result.error.error_message).to eq("interval count must be a positive integer, got 0")
      expect(result.schedule).to be_nil
    end

    context "when the invalid override belongs to a later phase" do
      before do
        contract_rate_card.rate_phases.sole.update!(position: 2)
        create(:rate_phase, organization:, plan_rate_card: nil, contract_rate_card:,
          position: 1, code: "valid_intro", billing_interval_cycle_count: 2)
      end

      it "fails the build before the walker reaches that phase" do
        expect(result).not_to be_success
        expect(result.error.code).to eq("invalid_billing_schedule")
        expect(result.error.error_message).to eq("interval count must be a positive integer, got 0")
      end
    end
  end

  context "when the card has no rates at all" do
    before { rate_card.rates.destroy_all }

    it "cannot be scheduled" do
      expect(result).not_to be_success
      expect(result.error.error_code).to eq("rate_not_found")
    end
  end
end
