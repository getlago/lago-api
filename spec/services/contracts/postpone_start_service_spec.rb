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

  context "with a contract that starts later" do
    let(:started_at) { Time.utc(2026, 1, 10) }

    it "leaves it alone" do
      expect(result).to be_success
      expect(contract.reload).to have_attributes(started_at: Time.utc(2026, 2, 1), billing_anchor_date: nil)
    end
  end

  context "with a contract that has its own billing anchor date" do
    before { contract.update!(billing_anchor_date: Date.new(2026, 1, 15)) }

    it "keeps it" do
      expect(result).to be_success
      expect(contract.reload).to have_attributes(started_at:, billing_anchor_date: Date.new(2026, 1, 15))
    end
  end

  context "when the start falls on another day in the customer timezone" do
    before { contract.customer.update!(timezone: "America/New_York") }

    it "keeps the billing day the contract had" do
      planned_anchor = contract.effective_billing_anchor_date
      expect(result).to be_success
      expect(contract.reload.effective_billing_anchor_date).to eq(planned_anchor)
    end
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
