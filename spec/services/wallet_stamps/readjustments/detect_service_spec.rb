# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::Readjustments::DetectService do
  subject(:result) { described_class.call!(wallets:, amounts:) }

  let(:customer) { create(:customer) }
  let(:wallet_a) { create(:wallet, customer:, code: "wallet_a", priority: 1) }
  let(:wallet_b) { create(:wallet, customer:, code: "wallet_b", priority: 2) }
  let(:wallet_c) { create(:wallet, customer:, code: "wallet_c", priority: 3) }
  let(:wallets) { [wallet_a, wallet_b, wallet_c] }
  let(:period) { "2026-12-01T00:00:00Z" }

  def split(entries)
    {"sub" => {period => entries}}
  end

  context "when a later wallet covers part of a fee stamped with the first wallet's code" do
    let(:amounts) do
      {
        wallet_a => split("bm/wallet_a" => 1000),
        wallet_b => split("bm/wallet_a" => 500),
        wallet_c => {}
      }
    end

    it "reports the share, the payers and the overflow" do
      expect(result.items).to contain_exactly(
        described_class::Item.new(subscription_id: "sub", period_start: period, billable_metric_id: "bm", code: "wallet_a", share: 1000, payers: [["wallet_b", 500]])
      )
      expect(result.overflow).to eq({["sub", period, "bm", "wallet_a"] => {"wallet_b" => 500}})
    end
  end

  context "when two wallets after the stamped one cover its key" do
    let(:amounts) { {wallet_a => split("bm/wallet_a" => 1000), wallet_b => split("bm/wallet_a" => 300), wallet_c => split("bm/wallet_a" => 200)} }

    it "reports the overflow of the key per payer, so a payer that takes the bucket of another is seen" do
      expect(result.overflow).to eq({["sub", period, "bm", "wallet_a"] => {"wallet_b" => 300, "wallet_c" => 200}})
    end
  end

  context "when the wallet covers nothing of its own key" do
    let(:amounts) { {wallet_a => {}, wallet_b => split("bm/wallet_a" => 1500)} }

    it "has a share of 0" do
      expect(result.items.map { [it.code, it.share, it.payers] }).to eq([["wallet_a", 0, [["wallet_b", 1500]]]])
    end
  end

  context "when payers are several, in application order" do
    let(:amounts) { {wallet_a => split("bm/wallet_a" => 1000), wallet_c => split("bm/wallet_a" => 200), wallet_b => split("bm/wallet_a" => 300)} }

    it "lists them in the order of the wallets" do
      expect(result.items.sole.payers).to eq([["wallet_b", 300], ["wallet_c", 200]])
    end
  end

  context "when every stamped fee is covered by its own wallet" do
    let(:amounts) { {wallet_a => split("bm/wallet_a" => 1000, "bm" => 400), wallet_b => split("bm/wallet_b" => 200, "bm" => 100)} }

    it "reports nothing" do
      expect(result.items).to eq([])
      expect(result.overflow).to eq({})
    end
  end

  context "when the code is carried by no active wallet" do
    let(:amounts) { {wallet_a => split("bm/ghost" => 1000), wallet_b => split("bm/ghost" => 500)} }

    it "reports nothing" do
      expect(result.items).to eq([])
    end
  end

  context "when only a wallet before the stamped one covers the key" do
    let(:amounts) { {wallet_a => split("bm/wallet_b" => 500), wallet_b => split("bm/wallet_b" => 100)} }

    it "never counts it: a move does not go back" do
      expect(result.items).to eq([])
    end
  end

  context "when a payer has no code" do
    let(:wallet_b) { create(:wallet, customer:, code: nil, priority: 2) }
    let(:amounts) { {wallet_a => split("bm/wallet_a" => 1000), wallet_b => split("bm/wallet_a" => 500), wallet_c => split("bm/wallet_a" => 50)} }

    it "skips it" do
      expect(result.items.sole.payers).to eq([["wallet_c", 50]])
    end
  end

  context "when the split holds subscriptions and periods apart" do
    let(:amounts) do
      {
        wallet_a => {"sub" => {period => {"bm/wallet_a" => 1000}, "2026-11-01T00:00:00Z" => {"bm/wallet_a" => 10}}},
        wallet_b => {"sub" => {period => {"bm/wallet_a" => 500}}, "other" => {period => {"bm/wallet_a" => 7}}}
      }
    end

    it "reports each key apart" do
      expect(result.overflow).to eq({["sub", period, "bm", "wallet_a"] => {"wallet_b" => 500}, ["other", period, "bm", "wallet_a"] => {"wallet_b" => 7}})
    end
  end

  describe ".for_customer" do
    subject(:result) { described_class.for_customer(customer) }

    before do
      wallet_a.update!(ongoing_billable_metric_amounts: split("bm/wallet_a" => 1000))
      wallet_b.update!(ongoing_billable_metric_amounts: split("bm/wallet_a" => 500))
    end

    it "reads the split the wallets store" do
      expect(result.overflow).to eq({["sub", period, "bm", "wallet_a"] => {"wallet_b" => 500}})
    end

    it "leaves out a terminated wallet" do
      wallet_b.update!(status: :terminated, terminated_at: Time.current)

      expect(result.overflow).to eq({})
    end
  end
end
