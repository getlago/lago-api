# frozen_string_literal: true

require "rails_helper"

RSpec.describe Contracts::PostponeStartService do
  subject(:result) { described_class.call(contract:, started_at:) }

  let(:contract) { create(:contract, status:, started_at: Time.utc(2026, 2, 1)) }
  let(:status) { :pending }
  let(:started_at) { Time.utc(2026, 3, 10, 14) }

  it "moves the start and keeps the planned billing day" do
    expect(result).to be_success
    expect(contract.reload).to have_attributes(started_at:, billing_anchor_date: Date.new(2026, 2, 1), status: "pending")
  end

  context "with an active contract" do
    let(:status) { :active }

    it "leaves it alone" do
      expect(result).to be_success
      expect(contract.reload.started_at).to eq(Time.utc(2026, 2, 1))
    end
  end

  context "without a contract" do
    let(:contract) { nil }

    it "fails with not found" do
      expect(result.error).to be_a(BaseService::NotFoundFailure)
    end
  end
end
