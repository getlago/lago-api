# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::Readjustments::ReadjustmentIds do
  it "builds the ids of the rows of a readjustment and recovers the original from either" do
    expect(described_class.reversal("e-1")).to eq("e-1-wallet-readjustment-reversal")
    expect(described_class.replacement("e-1")).to eq("e-1-wallet-readjustment-replacement")
    expect(described_class.original("e-1-wallet-readjustment-reversal")).to eq("e-1")
    expect(described_class.original("e-1-wallet-readjustment-replacement")).to eq("e-1")
    expect(described_class.original("e-1")).to eq("e-1")
  end

  it "matches the ids it builds with the LIKE pattern and the regex the reader sends to ClickHouse, and nothing else" do
    like = Regexp.new("\\A#{described_class::LIKE_PATTERN.gsub("%", ".*")}\\z")
    regex = Regexp.new(described_class::SUFFIX_REGEX)

    [described_class.reversal("e-1"), described_class.replacement("e-1")].each do |id|
      expect(id).to match(like)
      expect(id).to match(regex)
      expect(id.sub(regex, "")).to eq("e-1")
    end
    original = "e-1"
    other = "e-1-wallet-readjustment-other"

    expect(original).not_to match(like)
    expect(other).not_to match(regex)
  end
end
