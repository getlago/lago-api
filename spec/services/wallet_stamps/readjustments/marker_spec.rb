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

  it "clears" do
    described_class.write(customer, overflow:)
    described_class.clear(customer)

    expect(described_class.read(customer)).to eq({})
  end
end
