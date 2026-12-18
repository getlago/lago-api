# frozen_string_literal: true

require "rails_helper"

RSpec.describe CreditNotes::WalletCreditAmounts do
  subject(:amounts) { described_class.new(fees, previous, current) }

  let(:fees) do
    [20, 0].map.with_index do |wallet, index|
      build_stubbed(:fee, id: SecureRandom.uuid, created_at: Time.current + index.seconds, amount_cents: 100,
        precise_coupons_amount_cents: "0.5", precise_wallet_coverage_before_tax_amount_cents: wallet)
    end
  end
  let(:previous) { {} }
  let(:current) { fees.index_with(&:amount_cents).transform_keys(&:id) }

  it "books a shared coupon cent once even when only one fee uses a wallet" do
    expect(amounts).to have_attributes(subtotal: 200 - 20 - 1, coupon: 1)
  end

  it "keeps the same discount split for both fee orders and every partial credit boundary" do
    fees.permutation.each do |first, second|
      (1...100).each do |split|
        steps = [{}, {first.id => split}, {first.id => split, second.id => 100}, current]
        parts = steps.each_cons(2).map { |from, to| described_class.new([second, first], from, to) }
        expect(parts.sum(&:subtotal)).to eq(200 - 20 - 1)
        expect(parts.sum(&:coupon)).to eq(1)
        expect(parts.map(&:coupon)).to all(be >= 0)
        expect(parts.map(&:subtotal)).to all(be >= 0)
      end
    end
  end
end
