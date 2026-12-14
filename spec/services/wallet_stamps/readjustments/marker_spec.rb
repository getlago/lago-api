# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::Readjustments::Marker, cache: :memory do
  let(:customer) { create(:customer) }
  let(:overflow) { {["sub", "2026-12-01T00:00:00Z", "bm", "wallet_a"] => 500} }
  let(:watermark) { Time.zone.parse("2026-12-14 10:00:00") }

  it "reads nothing before a write" do
    expect(described_class.read(customer)).to eq({})
  end

  it "stores the watermark and the overflow of a customer" do
    described_class.write(customer, overflow:, watermark:)

    expect(described_class.read(customer)).to eq({watermark:, overflow:})
    expect(described_class.read(create(:customer))).to eq({})
  end

  it "keeps the watermark when only the overflow is written" do
    described_class.write(customer, overflow:, watermark:)
    described_class.write(customer, overflow: {})

    expect(described_class.read(customer)).to eq({watermark:, overflow: {}})
  end

  it "clears" do
    described_class.write(customer, overflow:, watermark:)
    described_class.clear(customer)

    expect(described_class.read(customer)).to eq({})
  end
end
