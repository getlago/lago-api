# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingSegments::CompatibleRuns do
  describe ".closing_segments_at" do
    subject(:closing_segments) { described_class.closing_segments_at(segments, timestamp) }

    let(:started_at) { Time.utc(2027, 2, 1) }
    let(:switch_at) { Time.utc(2027, 2, 15) }
    let(:ended_at) { Time.utc(2027, 3, 1) }
    let(:second_started_at) { switch_at }
    let(:timestamp) { second_started_at }
    let(:second_keys) { %w[region country] }
    let(:first) do
      BillingSegment.new(started_at:, ended_at: BillingSegment.inclusive_end(switch_at),
        rate_properties: {"pricing_group_keys" => %w[region country]})
    end
    let(:second) do
      BillingSegment.new(started_at: second_started_at, ended_at: BillingSegment.inclusive_end(ended_at),
        rate_properties: {"pricing_group_keys" => second_keys})
    end
    let(:segments) { [first, second] }

    it "selects the closing segment at the exact rate boundary" do
      expect(closing_segments).to eq([second])
    end

    it "selects full runs when no cutoff is supplied" do
      expect(described_class.closing_segments_at(segments)).to eq([second])
    end

    context "when queried just before the next segment starts" do
      let(:timestamp) { switch_at - BillingSegment::MICROSECOND / 2 }

      it "closes at the reached segment without selecting the future one" do
        expect(closing_segments).to eq([first])
      end
    end

    context "when grouping keys are reordered and repeated" do
      let(:second_keys) { %w[country region country] }

      it "keeps one run" do
        expect(closing_segments).to eq([second])
      end
    end

    context "when the grouping key set changes" do
      let(:second_keys) { ["zone"] }

      it "selects the close of each run" do
        expect(closing_segments).to eq([first, second])
      end
    end

    context "when coverage resumes after a gap" do
      let(:second_started_at) { switch_at + 1.day }

      it "keeps the separate runs" do
        expect(closing_segments).to eq([first, second])
      end

      context "when queried in the gap" do
        let(:timestamp) { switch_at + 1.hour }

        it "does not fall back to the earlier close" do
          expect(closing_segments).to eq([])
        end
      end
    end

    it "returns no close before coverage or at or after its exclusive end" do
      [started_at - 1.second, ended_at, ended_at + 1.second].each do |at|
        expect(described_class.closing_segments_at(segments, at)).to eq([])
      end
    end

    context "without segments" do
      let(:segments) { [] }

      it "returns no close" do
        expect(closing_segments).to eq([])
      end
    end
  end
end
