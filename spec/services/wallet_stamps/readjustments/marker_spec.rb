# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::Readjustments::Marker, cache: :memory do
  let(:customer) { create(:customer) }
  let(:overflow) { {["sub", "2026-12-01T00:00:00Z", "bm", "wallet_a"] => {"wallet_b" => 500}} }

  it "reads nothing before a write" do
    expect(described_class.read(customer)).to eq({})
  end

  it "stores the overflow of a customer" do
    described_class.write(customer, overflow:)

    expect(described_class.read(customer)).to eq({overflow:})
    expect(described_class.read(create(:customer))).to eq({})
  end

  describe "the unproven periods" do
    let(:period) { ["sub", "2026-12-01T00:00:00Z", "bm"] }

    it "reads nothing before a write" do
      expect(described_class.unproven(customer)).to eq({})
    end

    it "stores the invoice whose billed set a run could not prove, per period and metric, for a customer" do
      described_class.write_unproven(customer, {period => "inv-1"})

      expect(described_class.unproven(customer)).to eq({period => "inv-1"})
      expect(described_class.unproven(create(:customer))).to eq({})
    end

    it "outlives the skip entry, which is forgotten after an hour" do
      described_class.write_unproven(customer, {period => "inv-1"})

      travel(2.hours) { expect(described_class.unproven(customer)).to eq({period => "inv-1"}) }
    end

    it "is left by a cleared marker: the invoice is the same when the overflow comes back" do
      described_class.write_unproven(customer, {period => "inv-1"})
      described_class.clear(customer)

      expect(described_class.unproven(customer)).to eq({period => "inv-1"})
    end

    it "is deleted when emptied" do
      described_class.write_unproven(customer, {period => "inv-1"})
      described_class.write_unproven(customer, {})

      expect(Rails.cache.exist?(described_class.unproven_key(customer))).to be(false)
    end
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
      expect(change?({}, {key => {"wallet_b" => 1}})).to be(true)
    end

    it "is false for the same overflow" do
      expect(change?({key => {"wallet_b" => 500}}, {key => {"wallet_b" => 500}})).to be(false)
    end

    it "is false for a move of a cent, which the running-total rounding of the allocator causes" do
      expect(change?({key => {"wallet_b" => 500}}, {key => {"wallet_b" => 501}})).to be(false)
    end

    it "is false for a move of 99 subunits, the largest the 100 subunit rule keeps quiet" do
      expect(change?({key => {"wallet_b" => 500}}, {key => {"wallet_b" => 599}})).to be(false)
      expect(change?({key => {"wallet_b" => 599}}, {key => {"wallet_b" => 500}})).to be(false)
    end

    it "is true for a move of 100 subunits either way" do
      expect(change?({key => {"wallet_b" => 500}}, {key => {"wallet_b" => 600}})).to be(true)
      expect(change?({key => {"wallet_b" => 600}}, {key => {"wallet_b" => 500}})).to be(true)
    end

    it "is true when the total is the same but a payer took the bucket of another" do
      expect(change?({key => {"wallet_b" => 500}}, {key => {"wallet_c" => 500}})).to be(true)
      expect(change?({key => {"wallet_b" => 500, "wallet_c" => 200}}, {key => {"wallet_b" => 300, "wallet_c" => 400}})).to be(true)
    end

    it "is false for a shift under 100 subunits between payers the key already had" do
      expect(change?({key => {"wallet_b" => 300, "wallet_c" => 200}}, {key => {"wallet_b" => 250, "wallet_c" => 250}})).to be(false)
    end

    it "is true when a payer disappears with 100 subunits, and false with 99" do
      expect(change?({key => {"wallet_b" => 100, "wallet_c" => 200}}, {key => {"wallet_c" => 200}})).to be(true)
      expect(change?({key => {"wallet_b" => 99, "wallet_c" => 200}}, {key => {"wallet_c" => 200}})).to be(false)
    end

    it "is false for a payer that is new to the key at a cent, as the rounding of the allocator makes it flicker" do
      expect(change?({key => {"wallet_b" => 500}}, {key => {"wallet_b" => 500, "wallet_c" => 1}})).to be(false)
    end

    it "is true for a payer that is new to the key at 100 subunits" do
      expect(change?({key => {"wallet_b" => 500}}, {key => {"wallet_b" => 500, "wallet_c" => 100}})).to be(true)
    end

    it "is true when the total of the key moves exactly 100 over several payers, and false with 99" do
      expect(change?({key => {"wallet_b" => 300, "wallet_c" => 300}}, {key => {"wallet_b" => 350, "wallet_c" => 350}})).to be(true)
      expect(change?({key => {"wallet_b" => 300, "wallet_c" => 300}}, {key => {"wallet_b" => 349, "wallet_c" => 350}})).to be(false)
    end

    it "is true when one payer moves exactly 100 while the total moves less" do
      expect(change?({key => {"wallet_b" => 300, "wallet_c" => 300}}, {key => {"wallet_b" => 400, "wallet_c" => 250}})).to be(true)
      expect(change?({key => {"wallet_b" => 300, "wallet_c" => 300}}, {key => {"wallet_b" => 399, "wallet_c" => 250}})).to be(false)
    end

    it "is true when two payers each move 99 the same way, the total moving 198" do
      expect(change?({key => {"wallet_b" => 300, "wallet_c" => 300}}, {key => {"wallet_b" => 399, "wallet_c" => 399}})).to be(true)
    end

    it "is false when the overflow only lost a key" do
      expect(change?({key => {"wallet_b" => 500}}, {})).to be(false)
    end
  end

  describe ".known" do
    let(:key) { ["sub", "2026-12-01T00:00:00Z", "bm", "wallet_a"] }

    around { |example| freeze_time { example.run } }

    it "reads what was planned and what is skipped, empty when there is nothing" do
      expect(described_class.known(customer)).to eq({planned: {}, skipped: {}, skipped_at: {}})

      described_class.write(customer, overflow: {key => {"wallet_b" => 500}})
      described_class.write_skip(customer, overflow: {key => {"wallet_b" => 700}})

      expect(described_class.known(customer)).to eq({planned: {key => {"wallet_b" => 500}}, skipped: {key => {"wallet_b" => 700}}, skipped_at: {key => Time.current}})
    end

    it "carries a key with the time it was skipped, and gives a new one the time of the write" do
      other = ["sub", "2026-12-01T00:00:00Z", "bm", "wallet_b"]
      earlier = 30.minutes.ago

      described_class.write_skip(customer, overflow: {key => {"wallet_b" => 700}, other => {"wallet_b" => 100}}, skipped_at: {key => earlier})

      expect(described_class.known(customer)[:skipped_at]).to eq({key => earlier, other => Time.current})
    end

    it "drops a key skipped more than an hour ago, though a later write kept the entry alive" do
      other = ["sub", "2026-12-01T00:00:00Z", "bm", "wallet_b"]

      described_class.write_skip(customer, overflow: {key => {"wallet_b" => 700}, other => {"wallet_b" => 100}}, skipped_at: {key => 61.minutes.ago})

      expect(described_class.known(customer)).to include(skipped: {other => {"wallet_b" => 100}})
      expect(described_class.read_skip(customer)).to eq({overflow: {other => {"wallet_b" => 100}}})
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
      expect(described_class.changed(previous: {key => {"wallet_b" => 500}, other => {"wallet_b" => 500}}, current: {key => {"wallet_b" => 501}, other => {"wallet_b" => 700}, "new" => {"wallet_b" => 1}})).to eq({other => {"wallet_b" => 700}, "new" => {"wallet_b" => 1}})
    end
  end

  it "keeps both entries under keys that carry the version, so a writer can bump it on deploy" do
    described_class.write(customer, overflow:)
    described_class.write_skip(customer, overflow:)

    expect(described_class.key(customer)).to include("v#{described_class::VERSION}")
    expect(described_class.skip_key(customer)).to include("v#{described_class::VERSION}")
    expect(Rails.cache.read(described_class.key(customer))).to eq({overflow:})
  end

  it "makes the entries of an older version unreadable when a writer bumps it" do
    described_class.write(customer, overflow:)
    described_class.write_skip(customer, overflow:)

    stub_const("WalletStamps::Readjustments::Marker::VERSION", 2)

    expect(described_class.read(customer)).to eq({})
    expect(described_class.read_skip(customer)).to eq({})
    expect(described_class.known(customer)).to eq({planned: {}, skipped: {}, skipped_at: {}})
  end

  describe ".prune" do
    let(:key) { ["sub", "2026-12-01T00:00:00Z", "bm", "wallet_a"] }
    let(:other) { ["sub", "2026-12-01T00:00:00Z", "bm", "wallet_b"] }

    around { |example| freeze_time { example.run } }

    it "keeps the keys of both entries that are asked for, with the time they were skipped" do
      earlier = 30.minutes.ago
      described_class.write(customer, overflow: {key => {"wallet_b" => 500}, other => {"wallet_b" => 100}})
      described_class.write_skip(customer, overflow: {key => {"wallet_b" => 700}, other => {"wallet_b" => 100}}, skipped_at: {other => earlier})

      described_class.prune(customer, keys: [other])

      expect(described_class.read(customer)).to eq({overflow: {other => {"wallet_b" => 100}}})
      expect(described_class.known(customer)).to include(skipped: {other => {"wallet_b" => 100}}, skipped_at: {other => earlier})
    end

    it "writes nothing when no key has gone" do
      described_class.write(customer, overflow: {key => {"wallet_b" => 500}})
      allow(Rails.cache).to receive(:write).and_call_original

      described_class.prune(customer, keys: [key, other])

      expect(Rails.cache).not_to have_received(:write)
    end
  end

  it "clears" do
    described_class.write(customer, overflow:)
    described_class.clear(customer)

    expect(described_class.read(customer)).to eq({})
  end
end
