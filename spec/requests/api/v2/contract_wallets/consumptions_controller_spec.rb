# frozen_string_literal: true

require "rails_helper"

describe Api::V2::ContractWallets::ConsumptionsController do
  describe "GET /api/v2/contracts/:external_id/wallets/:wallet_code/consumptions" do
    subject { get_with_token(organization, "/api/v2/contracts/#{external_id}/wallets/#{wallet_code}/consumptions", query) }

    let(:organization) { create_default(:organization, feature_flags:) }
    let(:feature_flags) { %w[product_catalog catalog_wallets] }
    let(:customer) { create_default(:customer, organization:, external_id: "acme", currency: "USD") }
    let(:contract) { create(:contract, organization:, customer:, external_id: "acme-pro") }
    let(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "ai_credits", currency: "USD") }
    let(:external_id) { contract.external_id }
    let(:wallet_code) { contract_wallet.code }
    let(:query) { {} }
    let(:top_up) { create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet) }
    let(:invoice_application) do
      create(:catalog_wallet_transaction, :invoice_application, organization:, catalog_wallet: contract_wallet,
        invoice: create(:invoice, organization:, customer:))
    end
    let(:void) do
      create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, direction: "outbound", reason: "void",
        purchase_amount_cents: nil, remaining_credit_amount_cents: nil)
    end
    let(:fee_paid) do
      create(:catalog_wallet_consumption, organization:, inbound_transaction: top_up, outbound_transaction: invoice_application,
        credit_amount_cents: 3_025, created_at: Time.zone.parse("2026-10-03 10:00:00"))
    end
    let(:voided) do
      create(:catalog_wallet_consumption, organization:, inbound_transaction: top_up, outbound_transaction: void, fee: nil,
        credit_amount_cents: 1_000, created_at: Time.zone.parse("2026-10-02 10:00:00"))
    end

    before do
      fee_paid
      voided
      create(:catalog_wallet_consumption, organization:,
        inbound_transaction: create(:catalog_wallet_transaction, organization:,
          catalog_wallet: create(:catalog_wallet, organization:, customer:, contract:)))
    end

    include_examples "requires API permission", "contract_wallet", "read"

    it "returns the wallet's consumptions only, the latest first" do
      subject

      expect(response).to have_http_status(:success)
      expect(json).to eq(
        wallet_consumptions: [
          {
            lago_id: fee_paid.id,
            lago_wallet_id: contract_wallet.id,
            wallet_code: "ai_credits",
            lago_inbound_wallet_transaction_id: top_up.id,
            lago_outbound_wallet_transaction_id: invoice_application.id,
            lago_fee_id: fee_paid.fee_id,
            lago_invoice_id: invoice_application.invoice_id,
            currency: "USD",
            credit_amount_cents: 3_025,
            credit_amount: "30.25",
            created_at: "2026-10-03T10:00:00.000000Z",
            updated_at: fee_paid.updated_at.utc.strftime("%Y-%m-%dT%H:%M:%S.%6NZ")
          },
          {
            lago_id: voided.id,
            lago_wallet_id: contract_wallet.id,
            wallet_code: "ai_credits",
            lago_inbound_wallet_transaction_id: top_up.id,
            lago_outbound_wallet_transaction_id: void.id,
            lago_fee_id: nil,
            lago_invoice_id: nil,
            currency: "USD",
            credit_amount_cents: 1_000,
            credit_amount: "10.00",
            created_at: "2026-10-02T10:00:00.000000Z",
            updated_at: voided.updated_at.utc.strftime("%Y-%m-%dT%H:%M:%S.%6NZ")
          }
        ],
        meta: {next_cursor: nil, prev_cursor: nil}
      )
    end

    context "with the wallet_transaction_id filter" do
      let(:query) { {wallet_transaction_id: invoice_application.id} }

      it "returns the consumptions on that entry" do
        subject

        expect(json[:wallet_consumptions].map { it[:lago_id] }).to eq([fee_paid.id])
      end
    end

    context "with the invoice_id filter" do
      let(:query) { {invoice_id: invoice_application.invoice_id} }

      it "returns the consumptions that paid the invoice" do
        subject

        expect(json[:wallet_consumptions].map { it[:lago_id] }).to eq([fee_paid.id])
      end
    end

    [
      ["wallet_transaction_id is not a uuid", {wallet_transaction_id: "abc"}, "wallet_transaction_id"],
      ["invoice_id is not a uuid", {invoice_id: "abc"}, "invoice_id"],
      ["wallet_transaction_id is a list", {wallet_transaction_id: [SecureRandom.uuid]}, "wallet_transaction_id"]
    ].each do |description, filter, field|
      context "when #{description}" do
        let(:query) { filter }

        it "returns a validation error, rather than ignoring the filter" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(code: "validation_errors", details: [{code: "value_is_invalid", field:, meta: {}}])
        end
      end
    end

    context "when the organization is not on catalog wallets" do
      let(:feature_flags) { %w[product_catalog] }

      it "returns a forbidden error" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json).to eq(code: "feature_unavailable", details: [])
      end
    end

    context "when the wallet does not exist" do
      let(:wallet_code) { "unknown" }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("contract_wallet")
      end
    end

    context "when the wallet belongs to another contract" do
      let(:wallet_code) { create(:catalog_wallet, organization:, code: "other").code }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("contract_wallet")
      end
    end

    context "when the wallet is deleted" do
      let(:contract_wallet) do
        create(:catalog_wallet, organization:, customer:, contract:, code: "ai_credits", currency: "USD", deleted_at: Time.current)
      end

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("contract_wallet")
      end
    end

    context "when an ended contract reuses the external id" do
      before { create(:contract, :terminated, organization:, customer:, external_id: "acme-pro", started_at: 2.months.ago) }

      it "asks for the contract code" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "value_is_mandatory", field: "contract_code", meta: {}}])
      end
    end

    context "when the contract belongs to another organization" do
      let(:contract) { create(:contract, organization:, customer:, external_id: "acme-own") }
      let(:external_id) { "acme-pro" }

      before do
        other_organization = create(:organization, feature_flags:)
        other_customer = create(:customer, organization: other_organization, currency: "USD")
        other_contract = create(:contract, organization: other_organization, customer: other_customer, external_id: "acme-pro")
        create(:catalog_wallet, organization: other_organization, customer: other_customer, contract: other_contract, code: "ai_credits",
          currency: "USD")
      end

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("contract_wallet")
      end
    end

    it "loads the entries and their wallets in a fixed number of queries, whatever the number of consumptions" do
      path = "/api/v2/contracts/#{external_id}/wallets/#{wallet_code}/consumptions"
      record_loads = lambda do
        capture_sql { get_with_token(organization, path, query) }.count { it.start_with?('SELECT "catalog_wallet_transactions"."id", ', 'SELECT "catalog_wallets".') }
      end
      loads_for_two = record_loads.call

      2.times do
        create(:catalog_wallet_consumption, organization:,
          inbound_transaction: create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet))
      end

      expect(record_loads.call).to eq(loads_for_two)
      expect(json[:wallet_consumptions].size).to eq(4)
    end

    it_behaves_like "a cursor paginated v2 endpoint", collection: :wallet_consumptions, model: CatalogWalletConsumption do
      let(:paginated_path) { "/api/v2/contracts/#{contract.external_id}/wallets/#{contract_wallet.code}/consumptions" }
      let(:create_paginated_record) do
        ->(created_at) { create(:catalog_wallet_consumption, organization:, inbound_transaction: top_up, created_at:) }
      end
    end

    it_behaves_like "a v2 list filtered on created_at", collection: :wallet_consumptions do
      let(:filtered_path) { "/api/v2/contracts/#{contract.external_id}/wallets/#{contract_wallet.code}/consumptions" }
      let(:create_filtered_record) do
        ->(created_at) { create(:catalog_wallet_consumption, organization:, inbound_transaction: top_up, created_at:) }
      end
    end
  end
end
