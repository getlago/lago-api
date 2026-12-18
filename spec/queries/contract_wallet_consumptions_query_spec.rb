# frozen_string_literal: true

require "rails_helper"

describe ContractWalletConsumptionsQuery, type: :query do
  subject(:result) { described_class.call(organization:, pagination:, filters:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:contract_wallet) { create(:catalog_wallet, organization:) }
  let_it_be(:top_up) { create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet) }
  let_it_be(:grant) { create(:catalog_wallet_transaction, :billing_cycle_grant, organization:, catalog_wallet: contract_wallet) }
  let_it_be(:invoice_application) do
    create(:catalog_wallet_transaction, :invoice_application, organization:, catalog_wallet: contract_wallet)
  end
  let_it_be(:void) do
    create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, direction: "outbound", reason: "void",
      purchase_amount_cents: nil, remaining_credit_amount_cents: nil)
  end
  let_it_be(:top_up_paying_invoice) do
    create(:catalog_wallet_consumption, organization:, inbound_transaction: top_up, outbound_transaction: invoice_application,
      created_at: Time.zone.parse("2026-10-03 10:00:00"))
  end
  let_it_be(:grant_paying_invoice) do
    create(:catalog_wallet_consumption, organization:, inbound_transaction: grant, outbound_transaction: invoice_application,
      created_at: Time.zone.parse("2026-10-02 10:00:00"))
  end
  let_it_be(:top_up_voided) do
    create(:catalog_wallet_consumption, organization:, inbound_transaction: top_up, outbound_transaction: void, fee: nil,
      created_at: Time.zone.parse("2026-10-01 10:00:00"))
  end
  let_it_be(:other_wallet_consumption) do
    create(:catalog_wallet_consumption, organization:, created_at: Time.zone.parse("2026-10-04 10:00:00"))
  end

  let(:pagination) { nil }
  let(:filters) { {contract_wallet_id: contract_wallet.id} }

  before_all { create(:catalog_wallet_consumption, organization: create(:organization)) }

  it "returns the wallet's consumptions only, the latest first" do
    expect(result).to be_success
    expect(result.wallet_consumptions).to eq([top_up_paying_invoice, grant_paying_invoice, top_up_voided])
  end

  context "when consumptions share a creation time" do
    let(:filters) { {contract_wallet_id: tied_contract_wallet.id} }
    let(:tied_contract_wallet) { create(:catalog_wallet, organization:) }
    let(:tied_consumptions) do
      tied_top_up = create(:catalog_wallet_transaction, organization:, catalog_wallet: tied_contract_wallet)
      create_list(:catalog_wallet_consumption, 2, organization:, inbound_transaction: tied_top_up,
        created_at: Time.zone.parse("2026-10-05 10:00:00"))
    end

    before { tied_consumptions }

    it "orders them by id descending" do
      expect(result.wallet_consumptions).to eq(tied_consumptions.sort_by(&:id).reverse)
    end
  end

  context "without a wallet" do
    let(:filters) { {} }

    it "returns the consumptions of the organization" do
      expect(result.wallet_consumptions).to eq([other_wallet_consumption, top_up_paying_invoice, grant_paying_invoice, top_up_voided])
    end
  end

  context "when filtering by an inbound entry" do
    let(:filters) { {contract_wallet_id: contract_wallet.id, wallet_transaction_id: top_up.id} }

    it "returns what the entry paid" do
      expect(result.wallet_consumptions).to eq([top_up_paying_invoice, top_up_voided])
    end
  end

  context "when filtering by an outbound entry" do
    let(:filters) { {contract_wallet_id: contract_wallet.id, wallet_transaction_id: invoice_application.id} }

    it "returns the entries that funded it" do
      expect(result.wallet_consumptions).to eq([top_up_paying_invoice, grant_paying_invoice])
    end
  end

  context "when filtering by invoice" do
    let(:filters) { {contract_wallet_id: contract_wallet.id, invoice_id: invoice_application.invoice_id} }

    before do
      other_invoice_application = create(:catalog_wallet_transaction, :invoice_application, organization:, catalog_wallet: contract_wallet)
      create(:catalog_wallet_consumption, organization:, inbound_transaction: top_up, outbound_transaction: other_invoice_application)
    end

    it "returns the consumptions that paid its fees, not the voids nor another invoice's" do
      expect(result.wallet_consumptions).to eq([top_up_paying_invoice, grant_paying_invoice])
    end
  end

  context "when filtering by an entry and an invoice" do
    let(:filters) do
      {contract_wallet_id: contract_wallet.id, wallet_transaction_id: top_up.id, invoice_id: invoice_application.invoice_id}
    end

    it "returns the consumptions matching both" do
      expect(result.wallet_consumptions).to eq([top_up_paying_invoice])
    end
  end

  context "when filtering by an entry of another wallet" do
    let(:filters) { {contract_wallet_id: contract_wallet.id, wallet_transaction_id: other_wallet_consumption.inbound_transaction_id} }

    it "returns nothing" do
      expect(result.wallet_consumptions).to be_empty
    end
  end

  [:wallet_transaction_id, :invoice_id].each do |filter|
    context "when the #{filter} is not a uuid" do
      let(:filters) { {contract_wallet_id: contract_wallet.id}.merge(filter => "abc") }

      it "fails on the filter, rather than matching what has none" do
        expect(result).to be_failure
        expect(result.error).to be_a(BaseQuery::FiltersFailure)
        expect(result.error.messages.keys).to eq([filter])
      end
    end
  end

  context "when filtering by creation date" do
    let(:filters) { {contract_wallet_id: contract_wallet.id, created_at_from: "2026-10-02T00:00:00Z", created_at_to: "2026-10-02T23:59:59Z"} }

    it "returns the consumptions created in the range" do
      expect(result.wallet_consumptions).to eq([grant_paying_invoice])
    end
  end
end
