# frozen_string_literal: true

require "rails_helper"

RSpec.describe CatalogWalletCreditAllocationsQuery do
  subject(:result) { described_class.call(organization:, pagination:, filters:, search_term:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:catalog_wallet) { create(:catalog_wallet, organization:) }
  let_it_be(:older_allocation) do
    create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, code: "older", created_at: 2.days.ago)
  end
  let_it_be(:newer_allocation) do
    create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, code: "newer", created_at: 1.day.ago)
  end

  let(:pagination) { nil }
  let(:filters) { {catalog_wallet_id: catalog_wallet.id} }
  let(:search_term) { nil }

  before_all do
    create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: create(:catalog_wallet, organization:))
    create(:catalog_wallet_credit_allocation)
    create(:catalog_wallet_transaction, :billing_cycle_grant, organization:, catalog_wallet:, credit_allocation: newer_allocation,
      source_cycle_started_at: Time.zone.parse("2026-09-01T00:00:00Z"))
  end

  it "returns the credit allocations of the wallet, newest first, with their grant counts and products loaded" do
    expect(result).to be_success
    expect(result.credit_allocations).to eq([newer_allocation, older_allocation])

    statements = capture_sql do
      expect(result.credit_allocations.map(&:granted_billing_cycles)).to eq([1, 0])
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

    before { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: create(:catalog_wallet, organization:), code: "older") }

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
    let_it_be(:other_catalog_wallet) { create(:catalog_wallet, organization:) }
    let_it_be(:allocations) do
      created_at = Time.zone.parse("2026-10-07 10:00:00")
      %w[first second].map do |code|
        create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: other_catalog_wallet, code:, created_at:)
      end
    end

    let(:filters) { {catalog_wallet_id: other_catalog_wallet.id} }

    it "orders them by id, descending" do
      expect(result.credit_allocations).to eq(allocations.sort_by(&:id).reverse)
    end
  end

  context "with a wallet of another organization" do
    let(:filters) { {catalog_wallet_id: create(:catalog_wallet_credit_allocation).catalog_wallet_id} }

    it "returns no credit allocation" do
      expect(result.credit_allocations).to be_empty
    end
  end

  context "with a deleted credit allocation" do
    before { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, deleted_at: Time.current) }

    it "leaves it out" do
      expect(result.credit_allocations).to eq([newer_allocation, older_allocation])
    end
  end
end
