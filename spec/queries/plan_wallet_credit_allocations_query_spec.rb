# frozen_string_literal: true

require "rails_helper"

RSpec.describe PlanWalletCreditAllocationsQuery do
  subject(:result) { described_class.call(organization:, pagination:, filters:, search_term:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:plan_wallet) { create(:plan_wallet, organization:) }
  let_it_be(:older_allocation) do
    create(:plan_wallet_credit_allocation, organization:, plan_wallet:, code: "older", created_at: 2.days.ago)
  end
  let_it_be(:newer_allocation) do
    create(:plan_wallet_credit_allocation, organization:, plan_wallet:, code: "newer", created_at: 1.day.ago)
  end

  let(:pagination) { nil }
  let(:filters) { {plan_wallet_id: plan_wallet.id} }
  let(:search_term) { nil }

  before_all do
    create(:plan_wallet_credit_allocation, organization:, plan_wallet: create(:plan_wallet, organization:))
    create(:plan_wallet_credit_allocation)
  end

  it "returns the credit allocations of the wallet, newest first, with their products loaded" do
    expect(result).to be_success
    expect(result.credit_allocations).to eq([newer_allocation, older_allocation])

    statements = capture_sql do
      result.credit_allocations.each { [it.product_code, it.product_filter_code] }
    end
    expect(statements).to be_empty
  end

  context "with a page size" do
    let(:pagination) { {page: 2, limit: 1} }

    it "returns that page" do
      expect(result.credit_allocations).to eq([older_allocation])
      expect(result.credit_allocations.total_count).to eq(2)
    end
  end

  context "with a search term" do
    let(:search_term) { "OLD" }

    before { create(:plan_wallet_credit_allocation, organization:, plan_wallet: create(:plan_wallet, organization:), code: "older") }

    it "returns the credit allocations of the wallet whose code contains it, ignoring case" do
      expect(result.credit_allocations).to eq([older_allocation])
    end

    context "when no code contains it" do
      let(:search_term) { "unknown" }

      it "returns no credit allocation" do
        expect(result.credit_allocations).to be_empty
      end
    end
  end

  context "with the same creation time" do
    let_it_be(:other_plan_wallet) { create(:plan_wallet, organization:) }
    let_it_be(:allocations) do
      created_at = Time.zone.parse("2026-10-07 10:00:00")
      %w[first second].map do |code|
        create(:plan_wallet_credit_allocation, organization:, plan_wallet: other_plan_wallet, code:, created_at:)
      end
    end

    let(:filters) { {plan_wallet_id: other_plan_wallet.id} }

    it "orders them by id, descending" do
      expect(result.credit_allocations).to eq(allocations.sort_by(&:id).reverse)
    end
  end

  context "with a wallet of another organization" do
    let(:filters) { {plan_wallet_id: create(:plan_wallet_credit_allocation).plan_wallet_id} }

    it "returns no credit allocation" do
      expect(result.credit_allocations).to be_empty
    end
  end

  context "with a deleted credit allocation" do
    before { create(:plan_wallet_credit_allocation, organization:, plan_wallet:, deleted_at: Time.current) }

    it "leaves it out" do
      expect(result.credit_allocations).to eq([newer_allocation, older_allocation])
    end
  end
end
