# frozen_string_literal: true

require "rails_helper"

RSpec.describe Billing::Segments do
  # Only effective_from is read, so the cases below stay free of the catalog.
  def rate(code, effective_from)
    Struct.new(:code, :effective_from).new(code, effective_from)
  end

  def windows(segments)
    segments.map { |segment| [segment.started_at.to_date.to_s, segment.ended_at.to_date.to_s, segment.rate&.code] }
  end

  # The window is anything answering started_at/ended_at — a Cycle in production.
  def window_of(from, to) = Struct.new(:started_at, :ended_at).new(from, to)

  let(:window) { window_of(Time.utc(2026, 9, 10), Time.utc(2026, 10, 10)) }

  describe ".at" do
    let(:first_price) { rate("first", Time.utc(2026, 9, 12)) }
    let(:cut) { Time.utc(2026, 9, 25) }
    let(:next_price) { rate("next", cut) }
    let(:rates) { [next_price, first_price, rate("ignored-tie", cut)] }

    it "returns the whole slice and the first input rate at a tied boundary" do
      [cut, cut + 1.day].each do |timestamp|
        expect(described_class.at(window, timestamp:, rates:)).to have_attributes(
          started_at: cut, ended_at: window.ended_at, rate: next_price
        )
      end
    end

    it "returns the preceding slice up to the boundary, starting at its effective date" do
      expect(described_class.at(window, timestamp: cut - 1.second, rates:)).to have_attributes(
        started_at: first_price.effective_from, ended_at: cut, rate: first_price
      )
    end

    it "clips a rate that predates the window to the window start" do
      earlier = rate("earlier", window.started_at - 1.day)

      expect(described_class.at(window, timestamp: window.started_at, rates: [earlier])).to have_attributes(
        started_at: window.started_at, ended_at: window.ended_at, rate: earlier
      )
    end

    it "returns nothing outside priced coverage, including the exclusive end" do
      [window.started_at - 1.second, window.started_at, window.ended_at, window.ended_at + 1.second].each do |timestamp|
        expect(described_class.at(window, timestamp:, rates:)).to be_nil
      end
    end
  end

  describe ".within" do
    it "leaves a window whole when no rate changes inside it" do
      segments = described_class.within(window, rates: [rate("v1", Time.utc(2026, 1, 1))])

      expect(windows(segments)).to eq([["2026-09-10", "2026-10-10", "v1"]])
    end

    # QA plan R3b — a mid-window change splits the cycle into two priced windows.
    it "cuts the window where a rate takes effect inside it" do
      rates = [rate("v1", Time.utc(2026, 1, 1)), rate("v2", Time.utc(2026, 9, 25))]

      expect(windows(described_class.within(window, rates:))).to eq(
        [
          ["2026-09-10", "2026-09-25", "v1"],
          ["2026-09-25", "2026-10-10", "v2"]
        ]
      )
    end

    it "cuts once per change" do
      rates = [
        rate("v1", Time.utc(2026, 1, 1)),
        rate("v2", Time.utc(2026, 9, 20)),
        rate("v3", Time.utc(2026, 9, 30))
      ]

      expect(windows(described_class.within(window, rates:))).to eq(
        [
          ["2026-09-10", "2026-09-20", "v1"],
          ["2026-09-20", "2026-09-30", "v2"],
          ["2026-09-30", "2026-10-10", "v3"]
        ]
      )
    end

    # QA plan R3a — "effective date ON a boundary (no split)". The change is simply the
    # rate in force from the first instant, so there is nothing to cut.
    it "does not cut for a change landing on the window's start" do
      rates = [rate("v1", Time.utc(2026, 1, 1)), rate("v2", Time.utc(2026, 9, 10))]

      expect(windows(described_class.within(window, rates:))).to eq([["2026-09-10", "2026-10-10", "v2"]])
    end

    it "does not cut for a change landing on the window's end" do
      rates = [rate("v1", Time.utc(2026, 1, 1)), rate("v2", Time.utc(2026, 10, 10))]

      expect(windows(described_class.within(window, rates:))).to eq([["2026-09-10", "2026-10-10", "v1"]])
    end

    it "keeps the whole window unpriced while no rate is in force" do
      segments = described_class.within(window, rates: [rate("v1", Time.utc(2027, 1, 1))])

      expect(windows(segments)).to eq([["2026-09-10", "2026-10-10", nil]])
    end

    it "keeps the unpriced period before the first rate takes effect" do
      segments = described_class.within(window, rates: [rate("v1", Time.utc(2026, 9, 25))])

      expect(windows(segments)).to eq([
        ["2026-09-10", "2026-09-25", nil],
        ["2026-09-25", "2026-10-10", "v1"]
      ])
    end

    it "keeps the window unpriced when the first rate starts at its exclusive end" do
      segments = described_class.within(window, rates: [rate("v1", window.ended_at)])

      expect(windows(segments)).to eq([["2026-09-10", "2026-10-10", nil]])
    end

    it "does not require the rates to be ordered" do
      rates = [rate("v2", Time.utc(2026, 9, 25)), rate("v1", Time.utc(2026, 1, 1))]

      expect(windows(described_class.within(window, rates:)).map(&:last)).to eq(%w[v1 v2])
    end

    it "uses the first input rate for ties at and inside the window start" do
      change = Time.utc(2026, 9, 25)
      rates = [
        rate("change", change), rate("start", window.started_at), rate("ignored-start", window.started_at),
        rate("ignored-change", change)
      ]

      expect(windows(described_class.within(window, rates:))).to eq([
        ["2026-09-10", "2026-09-25", "start"], ["2026-09-25", "2026-10-10", "change"]
      ])
    end

    it "keeps the whole window unpriced when there are no rates" do
      expect(windows(described_class.within(window, rates: []))).to eq([["2026-09-10", "2026-10-10", nil]])
    end

    it "covers the whole window without gaps or overlap, including the unpriced period" do
      rates = [
        rate("v1", Time.utc(2026, 9, 15)),
        rate("v2", Time.utc(2026, 9, 20)),
        rate("v3", Time.utc(2026, 9, 30))
      ]
      segments = described_class.within(window, rates:)

      expect(segments.first.started_at).to eq(window.started_at)
      expect(segments.last.ended_at).to eq(window.ended_at)
      expect(segments.each_cons(2).all? { |before, after| before.ended_at == after.started_at }).to be(true)
    end

    context "when all 300 rates take effect inside the window" do
      let(:reads) { Hash.new(0) }
      let(:rates) do
        tracked_rate = Struct.new(:starts_at, :reads) do
          def effective_from
            reads[:effective_from] += 1
            starts_at
          end
        end
        Array.new(300) { |index| tracked_rate.new(window.started_at + (index + 1).hours, reads) }
      end

      it "prices every slice without rescanning the history for each change" do
        segments = described_class.within(window, rates: rates.reverse)

        boundaries = [window.started_at, *rates.map(&:starts_at), window.ended_at]
        expect(segments.map { |slice| [slice.started_at, slice.ended_at] }).to eq(boundaries.each_cons(2).to_a)
        expect(segments.map(&:rate)).to eq([nil, *rates])
        expect(reads[:effective_from]).to be <= 3 * rates.size
      end
    end
  end
end
