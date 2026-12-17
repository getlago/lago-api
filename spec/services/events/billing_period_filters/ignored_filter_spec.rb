# frozen_string_literal: true

require "rails_helper"

RSpec.describe Events::BillingPeriodFilters::IgnoredFilter do
  let(:windows) { [[Time.utc(2026, 11, 10), Time.utc(2026, 11, 15)], [Time.utc(2026, 11, 20), nil]] }

  describe ".within" do
    it "adds the parts of the window the filter applies in" do
      expect(described_class.within({"size" => ["512"]}, windows)).to eq({"size" => ["512"], described_class::WITHIN_KEY => windows})
    end
  end

  describe ".split" do
    it "returns the property conditions and the parts of the window" do
      expect(described_class.split({"size" => ["512"], described_class::WITHIN_KEY => windows})).to eq([{"size" => ["512"]}, windows])
    end

    it "returns no parts for a filter applying over the whole window" do
      expect(described_class.split({"size" => ["512"]})).to eq([{"size" => ["512"]}, nil])
    end
  end
end
