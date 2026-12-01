# frozen_string_literal: true

require "rails_helper"

RSpec.describe Billing::Cycle do
  subject(:duration) { cycle.duration_in_days }

  let(:timezone) { "UTC" }
  let(:started_at) { Time.utc(2027, 1, 1) }
  let(:ended_at) { Time.utc(2027, 2, 1) }
  let(:calendar) do
    Billing::Calendar.new(anchor_date: Date.new(2027, 1, 1), interval: Billing::Interval.new(count: 1, unit: :month), timezone:)
  end
  let(:cycle) { described_class.new(index: 0, started_at:, ended_at:, phase: Billing::Phase.default, calendar:) }

  it "counts the full half-open cycle" do
    expect(duration).to eq(31)
  end

  context "when the cycle is shortened" do
    let(:ended_at) { Time.utc(2027, 1, 21) }

    it "counts only the days inside the cycle" do
      expect(duration).to eq(20)
    end
  end

  context "when the customer's cycle crosses daylight saving time" do
    let(:timezone) { "America/New_York" }
    let(:started_at) { Time.find_zone!(timezone).local(2027, 3, 1) }
    let(:ended_at) { Time.find_zone!(timezone).local(2027, 4, 1) }

    it "counts local days rather than elapsed 24-hour periods" do
      expect(duration).to eq(31)
    end
  end

  context "when the cycle starts part-way through a local day" do
    let(:timezone) { "Asia/Kolkata" }
    let(:started_at) { Time.find_zone!(timezone).local(2027, 1, 1, 12) }
    let(:ended_at) { Time.find_zone!(timezone).local(2027, 1, 3) }

    it "counts local midnights belonging to this cycle" do
      expect(duration).to eq(1)
    end
  end

  context "when the cycle start is missing" do
    let(:started_at) { nil }

    it "leaves invalid bounds for the caller to validate" do
      expect(duration).to be_nil
    end
  end

  context "when the cycle end is missing" do
    let(:ended_at) { nil }

    it "leaves invalid bounds for the caller to validate" do
      expect(duration).to be_nil
    end
  end
end
