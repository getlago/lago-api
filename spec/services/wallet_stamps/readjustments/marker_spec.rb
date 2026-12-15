# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::Readjustments::Marker, cache: :memory do
  let(:customer) { create(:customer) }
  let(:overflow) { {["sub", "2026-12-01T00:00:00Z", "bm", "wallet_a"] => 500} }

  it "reads nothing before a write" do
    expect(described_class.read(customer)).to eq({})
  end

  it "stores the overflow of a customer" do
    described_class.write(customer, overflow:)

    expect(described_class.read(customer)).to eq({overflow:})
    expect(described_class.read(create(:customer))).to eq({})
  end

  describe "the skip" do
    it "is kept apart from the marker" do
      described_class.write_skip(customer, overflow:)

      expect(described_class.read_skip(customer)).to eq({overflow:})
      expect(described_class.read(customer)).to eq({})
    end

    it "is forgotten after an hour, so the guard is asked again" do
      described_class.write_skip(customer, overflow:)

      travel(59.minutes) { expect(described_class.read_skip(customer)).to eq({overflow:}) }
      travel(61.minutes) { expect(described_class.read_skip(customer)).to eq({}) }
    end

    it "goes with the marker when it is cleared" do
      described_class.write(customer, overflow:)
      described_class.write_skip(customer, overflow:)
      described_class.clear(customer)

      expect(described_class.read_skip(customer)).to eq({})
    end

    it "can be cleared alone" do
      described_class.write(customer, overflow:)
      described_class.write_skip(customer, overflow:)
      described_class.clear_skip(customer)

      expect(described_class.read_skip(customer)).to eq({})
      expect(described_class.read(customer)).to eq({overflow:})
    end
  end

  describe ".meaningful_change?" do
    let(:key) { ["sub", "2026-12-01T00:00:00Z", "bm", "wallet_a"] }

    def change?(previous, current)
      described_class.meaningful_change?(previous:, current:)
    end

    it "is true for a key the marker does not hold" do
      expect(change?({}, {key => 1})).to be(true)
    end

    it "is false for the same overflow" do
      expect(change?({key => 500}, {key => 500})).to be(false)
    end

    it "is false for a move of a cent, which the running-total rounding of the allocator causes" do
      expect(change?({key => 500}, {key => 501})).to be(false)
    end

    it "is false for a move of 99 subunits, the largest the 100 subunit rule keeps quiet" do
      expect(change?({key => 500}, {key => 599})).to be(false)
      expect(change?({key => 599}, {key => 500})).to be(false)
    end

    it "is true for a move of 100 subunits either way" do
      expect(change?({key => 500}, {key => 600})).to be(true)
      expect(change?({key => 600}, {key => 500})).to be(true)
    end

    it "is false when the overflow only lost a key" do
      expect(change?({key => 500}, {})).to be(false)
    end
  end

  describe ".known" do
    let(:key) { ["sub", "2026-12-01T00:00:00Z", "bm", "wallet_a"] }

    around { |example| freeze_time { example.run } }

    it "reads what was planned and what is skipped, empty when there is nothing" do
      expect(described_class.known(customer)).to eq({planned: {}, skipped: {}, skipped_at: {}})

      described_class.write(customer, overflow: {key => 500})
      described_class.write_skip(customer, overflow: {key => 700})

      expect(described_class.known(customer)).to eq({planned: {key => 500}, skipped: {key => 700}, skipped_at: {key => Time.current}})
    end

    it "carries a key with the time it was skipped, and gives a new one the time of the write" do
      other = ["sub", "2026-12-01T00:00:00Z", "bm", "wallet_b"]
      earlier = 30.minutes.ago

      described_class.write_skip(customer, overflow: {key => 700, other => 100}, skipped_at: {key => earlier})

      expect(described_class.known(customer)[:skipped_at]).to eq({key => earlier, other => Time.current})
    end

    it "drops a key skipped more than an hour ago, though a later write kept the entry alive" do
      other = ["sub", "2026-12-01T00:00:00Z", "bm", "wallet_b"]

      described_class.write_skip(customer, overflow: {key => 700, other => 100}, skipped_at: {key => 61.minutes.ago})

      expect(described_class.known(customer)).to include(skipped: {other => 100})
      expect(described_class.read_skip(customer)).to eq({overflow: {other => 100}})
    end

    it "is one cache round trip" do
      allow(Rails.cache).to receive(:read_multi).and_call_original
      allow(Rails.cache).to receive(:read).and_call_original

      described_class.known(customer)

      expect(Rails.cache).to have_received(:read_multi).once
      expect(Rails.cache).not_to have_received(:read)
    end
  end

  describe ".changed" do
    let(:key) { ["sub", "2026-12-01T00:00:00Z", "bm", "wallet_a"] }
    let(:other) { ["sub", "2026-12-01T00:00:00Z", "bm", "wallet_b"] }

    it "keeps the keys that are new or moved by 100 subunits, with their current amount" do
      expect(described_class.changed(previous: {key => 500, other => 500}, current: {key => 501, other => 700, "new" => 1})).to eq({other => 700, "new" => 1})
    end
  end

  it "keeps both entries under keys that carry the version, so a writer can bump it on deploy" do
    described_class.write(customer, overflow:)
    described_class.write_skip(customer, overflow:)

    expect(described_class.key(customer)).to include("v#{described_class::VERSION}")
    expect(described_class.skip_key(customer)).to include("v#{described_class::VERSION}")
    expect(Rails.cache.read(described_class.key(customer))).to eq({overflow:})
  end

  it "clears" do
    described_class.write(customer, overflow:)
    described_class.clear(customer)

    expect(described_class.read(customer)).to eq({})
  end
end
