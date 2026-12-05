# frozen_string_literal: true

require "rails_helper"

RSpec.describe Wallets::TargetFirstOrder do
  let(:customer) { create(:customer) }
  let(:first) { create(:wallet, customer:, code: "first", priority: 1) }
  let(:second) { create(:wallet, customer:, code: "second", priority: 2) }
  let(:third) { create(:wallet, customer:, code: "third", priority: 3) }
  let(:wallets) { [first, second, third] }

  describe ".call" do
    it "puts the wallet with the target code first and keeps the others in order" do
      expect(described_class.call(wallets, "third")).to eq([third, first, second])
    end

    it "keeps the order when the target is already first" do
      expect(described_class.call(wallets, "first")).to eq(wallets)
    end

    it "keeps the order when no wallet has the code" do
      expect(described_class.call(wallets, "ghost")).to eq(wallets)
    end

    it "keeps the order without a code" do
      expect(described_class.call(wallets, nil)).to eq(wallets)
      expect(described_class.call(wallets, "")).to eq(wallets)
    end
  end

  describe ".target" do
    it "finds the wallet with the code" do
      expect(described_class.target(wallets, "second")).to eq(second)
    end

    it "returns nil when no wallet has the code or there is no code" do
      expect(described_class.target(wallets, "ghost")).to be_nil
      expect(described_class.target(wallets, nil)).to be_nil
    end
  end
end
