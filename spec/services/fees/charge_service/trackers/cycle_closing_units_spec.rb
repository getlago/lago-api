# frozen_string_literal: true

require "rails_helper"

RSpec.describe Fees::ChargeService::Trackers::CycleClosingUnits do
  subject(:tracker) { described_class.new(maximum:) }

  let(:maximum) { false }
  let(:start) { Time.zone.local(2027, 1, 1) }
  let(:switch) { start + 2.weeks }
  let(:second_start) { switch }
  let(:first) { build(:billing_segment, cycle_started_at: start, ended_at: BillingSegment.inclusive_end(switch)) }
  let(:second) { build(:billing_segment, contract_rate_card: first.contract_rate_card, cycle_started_at: start, started_at: second_start) }
  let(:first_item) { Fees::ChargeService::MeteredItem.from_billing_segment(billing_segment: first) }
  let(:second_item) { Fees::ChargeService::MeteredItem.from_billing_segment(billing_segment: second) }
  let(:zero_observation) do
    BillableMetrics::Aggregations::BaseService::Result.new.tap do |group|
      group.aggregation = 0
      group.count = 1
    end.freeze
  end

  it "retains an observed zero through a contiguous eventless segment" do
    expect(tracker.apply_closing_values?).to be(false)
    expect(tracker.apply_carry_over?).to be(false)
    expect(tracker.apply_closing_values?(groups: [zero_observation])).to be(true)

    expect { |block| tracker.each_closing_value(metered_item: first_item, groups: [zero_observation], &block) }
      .to yield_with_args(zero_observation, 0, nil, nil)

    expect(tracker.apply_closing_values?).to be(true)
    expect { |block| tracker.each_closing_value(metered_item: second_item, groups: [], &block) }
      .to yield_with_args(nil, 0, nil, nil)
  end

  context "when coverage resumes after a gap" do
    let(:second_start) { switch + 1.day }

    it "does not carry the observed zero into the eventless segment" do
      expect { |block| tracker.each_closing_value(metered_item: first_item, groups: [zero_observation], &block) }
        .to yield_with_args(zero_observation, 0, nil, nil)
      expect { |block| tracker.each_closing_value(metered_item: second_item, groups: [], &block) }
        .not_to yield_control
    end
  end

  context "when pricing group keys are reordered" do
    let(:first) { super().tap { it.rate_properties = {"pricing_group_keys" => %w[region country]} } }
    let(:second) { super().tap { it.rate_properties = {"pricing_group_keys" => %w[country region]} } }
    let(:group) { {"region" => "EU", "country" => "FR"} }
    let(:observation) do
      BillableMetrics::Aggregations::BaseService::Result.new.tap do |result|
        result.aggregation = 5
        result.count = 1
        result.grouped_by = group
      end
    end

    shared_examples "a retained closing value" do
      it "carries the same group's closing value into the eventless segment" do
        expect { |block| tracker.each_closing_value(metered_item: first_item, groups: [observation], &block) }
          .to yield_with_args(observation, 5, group, nil)
        expect { |block| tracker.each_closing_value(metered_item: second_item, groups: [], &block) }
          .to yield_with_args(nil, 5, group, nil)
      end
    end

    include_examples "a retained closing value"

    context "when tracking a maximum" do
      let(:maximum) { true }

      include_examples "a retained closing value"
    end
  end

  context "with a pricing plan and grouped observations" do
    subject(:tracker) { described_class.new(maximum:, segments: [first, second]) }

    let(:first) { super().tap { it.rate_properties = {"pricing_group_keys" => ["region"]} } }
    let(:second) { super().tap { it.rate_properties = {"pricing_group_keys" => ["region"]} } }
    let(:europe) { {"region" => "EU"} }
    let(:united_states) { {"region" => "US"} }
    let(:first_europe) { observation(europe, "10.125", 2) }
    let(:first_united_states) { observation(united_states, "4.875", 1) }
    let(:second_europe) { observation(europe, "6.25", 3) }
    let(:closing_europe) { BigDecimal("6.25") }

    def observation(grouped_by, units, count)
      BillableMetrics::Aggregations::BaseService::Result.new.tap do |group|
        group.grouped_by = grouped_by
        group.aggregation = BigDecimal(units)
        group.count = count
      end
    end

    shared_examples "a run with real observation counts" do
      it "yields only at the close while counting observations even from eventless closing groups" do
        expect { |block| tracker.each_closing_value(metered_item: first_item, groups: [first_europe, first_united_states], &block) }
          .not_to yield_control
        expect { |block| tracker.each_closing_value(metered_item: second_item, groups: [second_europe], &block) }
          .to yield_successive_args(
            [second_europe, closing_europe, europe, 2 + 3],
            [nil, BigDecimal("4.875"), united_states, 1]
          )
      end
    end

    include_examples "a run with real observation counts"

    context "when tracking a maximum" do
      let(:maximum) { true }
      let(:closing_europe) { BigDecimal("10.125") }

      include_examples "a run with real observation counts"
    end

    context "when closing Percentage pricing has a fixed event fee" do
      let(:second) do
        super().tap do |segment|
          segment.rate_override = build(:rate_override, rate_model: :percentage)
          segment.rate_properties = segment.rate_properties.merge("rate" => "10", "fixed_amount" => "1")
        end
      end

      it "yields every segment for pricing without replacing its local event counts" do
        expect { |block| tracker.each_closing_value(metered_item: first_item, groups: [first_europe, first_united_states], &block) }
          .to yield_successive_args([first_europe, BigDecimal("10.125"), europe, nil], [first_united_states, BigDecimal("4.875"), united_states, nil])
        expect { |block| tracker.each_closing_value(metered_item: second_item, groups: [second_europe], &block) }
          .to yield_successive_args([second_europe, closing_europe, europe, nil], [nil, BigDecimal("4.875"), united_states, nil])
      end
    end
  end
end
