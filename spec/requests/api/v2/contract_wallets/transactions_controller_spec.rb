# frozen_string_literal: true

require "rails_helper"

describe Api::V2::ContractWallets::TransactionsController do
  let(:organization) { create(:organization, feature_flags:) }
  let(:feature_flags) { %w[product_catalog catalog_wallets] }
  let(:customer) { create(:customer, organization:, external_id: "acme", currency: "USD") }
  let(:contract) { create(:contract, organization:, customer:, external_id: "acme-pro") }
  let(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "ai_credits", currency: "USD") }
  let(:wallet_transaction) do
    create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, purchase_amount_cents: 5000,
      credit_amount_cents: 10_000, remaining_credit_amount_cents: 7500, priority: 10, external_id: "top-up-42",
      invoice_requires_successful_payment: false, created_at: Time.zone.parse("2026-10-03 10:00:00"))
  end
  let(:external_id) { contract.external_id }
  let(:wallet_code) { contract_wallet.code }
  let(:keys) do
    %i[
      lago_id external_id lago_wallet_id wallet_code lago_contract_id external_contract_id contract_code external_customer_id
      lago_invoice_id purchase_order_number lago_credit_allocation_id credit_allocation_code
      direction status reason allocation_type currency purchase_amount_cents invoice_requires_successful_payment credit_amount_cents
      credit_amount remaining_credit_amount_cents remaining_credit_amount priority settled_at failed_at created_at updated_at
    ]
  end

  shared_examples "requires the catalog_wallets flag" do
    context "when the organization is not on catalog wallets" do
      let(:feature_flags) { %w[product_catalog] }

      it "returns a forbidden error" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json).to eq(code: "feature_unavailable", details: [])
      end
    end
  end

  shared_examples "requires the contract wallet" do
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

    context "when the contract does not exist" do
      let(:external_id) { "unknown" }

      it "returns a not found error on the wallet" do
        subject

        expect(response).to be_v2_not_found_error("contract_wallet")
      end
    end

    context "when the contract belongs to another organization" do
      let(:contract) { create(:contract, organization: create(:organization), external_id: "acme-pro") }
      let(:contract_wallet) { create(:catalog_wallet, organization: contract.organization, contract:, code: "ai_credits") }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("contract_wallet")
      end
    end

    context "when an ended contract reuses the external id" do
      let(:ended_contract) do
        create(:contract, :terminated, organization:, customer:, external_id: "acme-pro", started_at: 2.months.ago)
      end

      before { ended_contract }

      it "asks for the contract code" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "value_is_mandatory", field: "contract_code", meta: {}}])
      end
    end
  end

  shared_examples "a refused top-up" do
    it "writes nothing" do
      expect { subject }
        .to not_change(CatalogWalletTransaction, :count)
        .and not_change(Invoice, :count)
        .and not_change(Fee, :count)
        .and not_change { contract_wallet.reload.balance_cents }
    end
  end

  describe "GET /api/v2/contracts/:external_id/wallets/:wallet_code/transactions" do
    subject { get_with_token(organization, "/api/v2/contracts/#{external_id}/wallets/#{wallet_code}/transactions", query) }

    let(:query) { {} }
    let(:credit_allocation) do
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, code: "monthly_allowance")
    end
    let(:pending_top_up) do
      create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: contract_wallet,
        created_at: Time.zone.parse("2026-10-02 10:00:00"))
    end
    let(:grant) do
      create(:catalog_wallet_transaction, :billing_cycle_grant, organization:, catalog_wallet: contract_wallet, credit_allocation:,
        created_at: Time.zone.parse("2026-10-01 10:00:00"))
    end
    let(:invoice_application) do
      create(:catalog_wallet_transaction, :invoice_application, organization:, catalog_wallet: contract_wallet,
        invoice: create(:invoice, organization:, customer:), created_at: Time.zone.parse("2026-09-30 10:00:00"))
    end

    before do
      wallet_transaction
      pending_top_up
      grant
      invoice_application
      create(:catalog_wallet_transaction, organization:, catalog_wallet: create(:catalog_wallet, organization:, customer:, contract:))
    end

    include_examples "requires API permission", "contract_wallet", "read"
    include_examples "requires the catalog_wallets flag"
    include_examples "requires the contract wallet"

    it "returns the wallet's transactions only, the latest first" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:wallet_transactions].map { it[:lago_id] })
        .to eq([wallet_transaction.id, pending_top_up.id, grant.id, invoice_application.id])
      expect(json[:wallet_transactions].map(&:keys)).to all(eq(keys))
      expect(json[:meta]).to eq(next_cursor: nil, prev_cursor: nil)
    end

    it "renders null purchase and remaining amounts on the outbound ones" do
      subject

      fields = %i[direction reason allocation_type purchase_amount_cents remaining_credit_amount_cents remaining_credit_amount]
      expect(json[:wallet_transactions].map { it.slice(*fields) })
        .to eq([
          {direction: "inbound", reason: "top_up", allocation_type: nil, purchase_amount_cents: 5000, remaining_credit_amount_cents: 7500,
           remaining_credit_amount: "75.00"},
          {direction: "inbound", reason: "top_up", allocation_type: nil, purchase_amount_cents: 0, remaining_credit_amount_cents: 10_000,
           remaining_credit_amount: "100.00"},
          {direction: "inbound", reason: "credit_allocation", allocation_type: "billing_cycle", purchase_amount_cents: 0,
           remaining_credit_amount_cents: 10_000, remaining_credit_amount: "100.00"},
          {direction: "outbound", reason: "invoice_application", allocation_type: nil, purchase_amount_cents: nil,
           remaining_credit_amount_cents: nil, remaining_credit_amount: nil}
        ])
    end

    it "renders the payment setting of a paid top-up, null on the other entries" do
      subject

      expect(json[:wallet_transactions].map { it.slice(:lago_id, :invoice_requires_successful_payment) })
        .to eq([
          {lago_id: wallet_transaction.id, invoice_requires_successful_payment: false},
          {lago_id: pending_top_up.id, invoice_requires_successful_payment: nil},
          {lago_id: grant.id, invoice_requires_successful_payment: nil},
          {lago_id: invoice_application.id, invoice_requires_successful_payment: nil}
        ])
    end

    it "renders each entry's external id, null when written without one" do
      subject

      expect(json[:wallet_transactions].map { it.slice(:lago_id, :external_id, :credit_amount_cents, :credit_amount) })
        .to eq([
          {lago_id: wallet_transaction.id, external_id: "top-up-42", credit_amount_cents: 10_000, credit_amount: "100.00"},
          {lago_id: pending_top_up.id, external_id: nil, credit_amount_cents: 10_000, credit_amount: "100.00"},
          {lago_id: grant.id, external_id: nil, credit_amount_cents: 10_000, credit_amount: "100.00"},
          {lago_id: invoice_application.id, external_id: nil, credit_amount_cents: 10_000, credit_amount: "100.00"}
        ])
    end

    context "when many transactions come from credit allocations", :bullet do
      before do
        create(:catalog_wallet_transaction, :billing_cycle_grant, organization:, catalog_wallet: contract_wallet,
          credit_allocation: create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, code: "weekly_allowance"))
      end

      it "renders them without a query per transaction" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:wallet_transactions].filter_map { it[:credit_allocation_code] }).to match_array(%w[monthly_allowance weekly_allowance])
      end
    end

    context "with the direction filter" do
      let(:query) { {direction: "outbound"} }

      it "returns the transactions in that direction" do
        subject

        expect(json[:wallet_transactions].map { it[:lago_id] }).to eq([invoice_application.id])
      end
    end

    context "with the status filter" do
      let(:query) { {status: "pending"} }

      it "returns the transactions in that status" do
        subject

        expect(json[:wallet_transactions].map { it[:lago_id] }).to eq([pending_top_up.id])
      end
    end

    context "with the reason filter" do
      let(:query) { {reason: "top_up"} }

      it "returns the transactions with that reason" do
        subject

        expect(json[:wallet_transactions].map { it[:lago_id] }).to eq([wallet_transaction.id, pending_top_up.id])
      end
    end

    context "with the credit_allocation_code filter" do
      let(:query) { {credit_allocation_code: "monthly_allowance"} }

      it "returns the transactions that credit allocation created" do
        subject

        expect(json[:wallet_transactions].map { it[:lago_id] }).to eq([grant.id])
      end
    end

    context "with several filters" do
      let(:query) { {direction: "inbound", status: "settled", reason: "credit_allocation"} }

      it "returns the transactions matching all of them" do
        subject

        expect(json[:wallet_transactions].map { it[:lago_id] }).to eq([grant.id])
      end
    end

    context "with an unknown status" do
      let(:query) { {status: "expired"} }

      it "returns a validation error with the statuses allowed" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(
          code: "validation_errors",
          details: [{code: "value_is_invalid", field: "status", meta: {allowed_values: %w[pending settled failed]}}]
        )
      end
    end

    context "with a list of reasons" do
      let(:query) { {reason: %w[top_up void]} }

      it "returns a validation error, rather than ignoring the filter" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "value_is_invalid", field: "reason", meta: {}}])
      end
    end

    context "with the metadata expansion" do
      let(:query) { {expands: %w[metadata]} }

      it "returns an invalid request error, as the list does not expand" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json).to eq(
          code: "expand_not_supported",
          details: [{code: "action_not_expandable", field: "expands", meta: {invalid_values: ["metadata"]}}]
        )
      end
    end

    context "when the wallet code contains a dot" do
      let(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "ai.credits", currency: "USD") }

      it "returns its transactions" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:wallet_transactions].map { it[:wallet_code] }.uniq).to eq(["ai.credits"])
      end
    end

    context "when the contract has ended" do
      let(:contract) { create(:contract, :terminated, organization:, customer:, external_id: "acme-pro") }

      it "returns the wallet's transactions" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:wallet_transactions].size).to eq(4)
      end
    end

    it_behaves_like "a cursor paginated v2 endpoint", collection: :wallet_transactions, model: CatalogWalletTransaction do
      let(:paginated_path) { "/api/v2/contracts/#{contract.external_id}/wallets/#{contract_wallet.code}/transactions" }
      let(:create_paginated_record) do
        ->(created_at) { create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, created_at:) }
      end
    end

    it_behaves_like "a v2 list filtered on created_at", collection: :wallet_transactions do
      let(:filtered_path) { "/api/v2/contracts/#{contract.external_id}/wallets/#{contract_wallet.code}/transactions" }
      let(:create_filtered_record) do
        ->(created_at) { create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, created_at:) }
      end
    end
  end

  describe "GET /api/v2/contracts/:external_id/wallets/:wallet_code/transactions/:id" do
    subject { get_with_token(organization, "/api/v2/contracts/#{external_id}/wallets/#{wallet_code}/transactions/#{id}", query) }

    let(:id) { wallet_transaction.id }
    let(:query) { {} }

    before { contract_wallet }

    include_examples "requires API permission", "contract_wallet", "read"
    include_examples "requires the catalog_wallets flag"
    include_examples "requires the contract wallet"

    it "returns the transaction" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:wallet_transaction]).to eq(
        lago_id: wallet_transaction.id,
        external_id: "top-up-42",
        lago_wallet_id: contract_wallet.id,
        wallet_code: "ai_credits",
        lago_contract_id: contract.id,
        external_contract_id: "acme-pro",
        contract_code: contract.code,
        external_customer_id: "acme",
        lago_invoice_id: nil,
        purchase_order_number: nil,
        lago_credit_allocation_id: nil,
        credit_allocation_code: nil,
        direction: "inbound",
        status: "settled",
        reason: "top_up",
        allocation_type: nil,
        currency: "USD",
        purchase_amount_cents: 5000,
        invoice_requires_successful_payment: false,
        credit_amount_cents: 10_000,
        credit_amount: "100.00",
        remaining_credit_amount_cents: 7500,
        remaining_credit_amount: "75.00",
        priority: 10,
        settled_at: wallet_transaction.settled_at.iso8601(6),
        failed_at: nil,
        created_at: "2026-10-03T10:00:00.000000Z",
        updated_at: wallet_transaction.updated_at.iso8601(6)
      )
    end

    context "when the transaction is outbound" do
      let(:invoice) { create(:invoice, organization:, customer:) }
      let(:wallet_transaction) do
        create(:catalog_wallet_transaction, :invoice_application, organization:, catalog_wallet: contract_wallet, invoice:,
          credit_amount_cents: 2500)
      end

      it "returns it with the invoice it paid and null purchase and remaining amounts" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:wallet_transaction]).to include(
          lago_invoice_id: invoice.id, direction: "outbound", status: "settled", reason: "invoice_application", allocation_type: nil,
          external_id: nil, purchase_amount_cents: nil, credit_amount_cents: 2500, credit_amount: "25.00", remaining_credit_amount_cents: nil,
          remaining_credit_amount: nil
        )
      end
    end

    context "when it does not exist" do
      let(:id) { SecureRandom.uuid }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("wallet_transaction")
      end
    end

    context "when the id is not a uuid" do
      let(:id) { "latest" }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("wallet_transaction")
      end
    end

    context "when it belongs to another wallet of the contract" do
      let(:id) do
        create(:catalog_wallet_transaction, organization:, catalog_wallet: create(:catalog_wallet, organization:, customer:, contract:)).id
      end

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("wallet_transaction")
      end
    end

    context "with the metadata expansion" do
      let(:query) { {expands: %w[metadata]} }

      it "returns a null metadata last" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:wallet_transaction].keys).to eq(keys + %i[metadata])
        expect(json[:wallet_transaction][:metadata]).to be_nil
      end

      context "when the transaction has metadata" do
        before { create(:item_metadata, organization:, owner: wallet_transaction, value: {"po_number" => "PO-42"}) }

        it "returns it" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:wallet_transaction][:metadata]).to eq(po_number: "PO-42")
        end
      end
    end

    context "when the transaction has metadata" do
      before { create(:item_metadata, organization:, owner: wallet_transaction, value: {"po_number" => "PO-42"}) }

      it "does not return it unless expanded" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:wallet_transaction].keys).to eq(keys)
      end
    end

    context "with an expansion it does not declare" do
      let(:query) { {expands: %w[invoice]} }

      it "returns an invalid request error" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:code]).to eq("invalid_expand")
      end
    end

    context "when the contract has ended" do
      let(:contract) { create(:contract, :terminated, organization:, customer:, external_id: "acme-pro") }

      it "returns the transaction" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:wallet_transaction][:lago_id]).to eq(wallet_transaction.id)
      end
    end
  end

  describe "POST /api/v2/contracts/:external_id/wallets/:wallet_code/transactions" do
    subject { post_with_token(organization, path, request_body) }

    let(:currency) { "USD" }
    let(:customer) { create(:customer, organization:, external_id: "acme", currency:) }
    let(:contract_wallet) do
      create(:catalog_wallet, organization:, customer:, contract:, code: "ai_credits", currency:, balance_cents: 2_000,
        top_up_min_amount_cents:, top_up_max_amount_cents:)
    end
    let(:other_wallet) do
      create(:catalog_wallet, organization: contract.organization, customer: contract.customer, contract:, code: "other_credits",
        balance_cents: 3_000)
    end
    let(:top_up_min_amount_cents) { nil }
    let(:top_up_max_amount_cents) { nil }
    let(:query_string) { "" }
    let(:path) { "/api/v2/contracts/#{external_id}/wallets/#{wallet_code}/transactions#{query_string}" }
    let(:top_up_external_id) { "top-up-0123456789abcdef" }
    let(:top_up_params) { {credit_amount: "100.50", external_id: top_up_external_id} }
    let(:request_body) { {wallet_transaction: top_up_params} }

    before do
      contract_wallet
      other_wallet
    end

    include_examples "requires API permission", "contract_wallet", "write"
    include_examples "requires the catalog_wallets flag"
    include_examples "requires the contract wallet"

    context "when the organization is not on the product catalog", product_catalog: false do
      let(:feature_flags) { %w[catalog_wallets] }

      it "returns a forbidden error" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json).to eq(code: "feature_unavailable", details: [])
      end
    end

    context "when the wallet does not exist" do
      let(:wallet_code) { "unknown" }

      context "without the wallet_transaction root" do
        let(:request_body) { {} }

        it "looks the wallet up before reading the body" do
          subject

          expect(response).to be_v2_not_found_error("contract_wallet")
        end
      end
    end

    it "settles a free top-up into the wallet" do
      expect { subject }
        .to change { contract_wallet.reload.balance_cents }.by(10_050)
        .and not_change { other_wallet.reload.balance_cents }
        .and not_change(Invoice, :count)

      expect(response).to have_http_status(:ok)
      expect(json[:wallet_transaction].keys).to eq(keys)
      expect(json[:wallet_transaction]).to include(
        lago_wallet_id: contract_wallet.id,
        wallet_code: "ai_credits",
        lago_invoice_id: nil,
        direction: "inbound",
        status: "settled",
        reason: "top_up",
        currency: "USD",
        external_id: top_up_external_id,
        purchase_amount_cents: 0,
        invoice_requires_successful_payment: nil,
        credit_amount_cents: 10_050,
        credit_amount: "100.50",
        remaining_credit_amount_cents: 10_050,
        remaining_credit_amount: "100.50",
        priority: 50,
        failed_at: nil
      )
      expect(json[:wallet_transaction][:settled_at]).to be_present
      expect(contract_wallet.transactions.sole.id).to eq(json[:wallet_transaction][:lago_id])
    end

    context "with a priority" do
      let(:top_up_params) { super().merge(priority: 10) }

      it "keeps the priority sent" do
        subject

        expect(response).to have_http_status(:ok)
        expect(json[:wallet_transaction][:priority]).to eq(10)
      end
    end

    [[nil, false], [false, false], [true, true], ["false", false], ["true", true]].each do |sent, returned|
      context "with an invoice_requires_successful_payment of #{sent.inspect}" do
        let(:top_up_params) { super().merge(invoice_requires_successful_payment: sent) }

        it "returns null, as a free top-up has no invoice" do
          subject

          expect(response).to have_http_status(:ok)
          expect(json[:wallet_transaction]).to include(status: "settled", invoice_requires_successful_payment: nil)
        end

        context "with a purchase amount" do
          let(:top_up_params) { super().merge(purchase_amount_cents: 5000) }

          it "returns #{returned}" do
            subject

            expect(response).to have_http_status(:ok)
            expect(json[:wallet_transaction]).to include(status: "pending", invoice_requires_successful_payment: returned)
          end
        end
      end
    end

    context "with metadata" do
      let(:top_up_params) { super().merge(metadata: {po_number: "PO-42", cost_center: nil}) }

      it "stores it with the entry, and answers without it" do
        expect { subject }.to change(Metadata::ItemMetadata, :count).by(1)

        expect(response).to have_http_status(:ok)
        expect(json[:wallet_transaction].keys).to eq(keys)
        expect(contract_wallet.transactions.sole.metadata.value).to eq({"po_number" => "PO-42", "cost_center" => nil})
      end

      it "returns it on the show with the metadata expansion" do
        subject
        lago_id = json[:wallet_transaction][:lago_id]

        get_with_token(organization, "#{path}/#{lago_id}", {expands: %w[metadata]})

        expect(response).to have_http_status(:success)
        expect(json[:wallet_transaction]).to include(lago_id:, metadata: {po_number: "PO-42", cost_center: nil})
      end
    end

    context "with the metadata expansion" do
      let(:query_string) { "?expands[]=metadata" }

      it "returns an invalid request error, as the top-up does not expand" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:code]).to eq("expand_not_supported")
      end
    end

    context "with fields the endpoint does not take" do
      let(:top_up_params) { super().merge(expiration: "2027-01-01", name: "Bonus") }

      it "ignores them" do
        subject

        expect(response).to have_http_status(:ok)
        expect(json[:wallet_transaction]).to include(status: "settled", credit_amount_cents: 10_050, credit_amount: "100.50")
      end
    end

    context "with a purchase amount" do
      let(:top_up_params) { super().merge(credit_amount: "100.00", purchase_amount_cents: 5000) }

      it "answers a pending entry, without the id of its invoice while it is hidden" do
        expect { subject }
          .to change(customer.invoices.where(invoice_type: :credit_purchase), :count).by(1)
          .and not_change { contract_wallet.reload.balance_cents }

        expect(response).to have_http_status(:ok)
        expect(customer.invoices.where(invoice_type: :credit_purchase).sole).to be_open
        expect(json[:wallet_transaction]).to include(
          status: "pending",
          external_id: top_up_external_id,
          purchase_amount_cents: 5000,
          invoice_requires_successful_payment: false,
          credit_amount_cents: 10_000,
          credit_amount: "100.00",
          settled_at: nil,
          lago_invoice_id: nil
        )
      end

      context "when the invoice waits for the payment" do
        let(:top_up_params) { super().merge(invoice_requires_successful_payment: true) }

        it "answers a pending entry without the id of its hidden invoice" do
          subject

          expect(response).to have_http_status(:ok)
          expect(contract_wallet.transactions.sole.invoice).to be_open
          expect(json[:wallet_transaction]).to include(status: "pending", invoice_requires_successful_payment: true, lago_invoice_id: nil)
        end
      end

      context "when the contract has a purchase order number" do
        let(:contract) { create(:contract, organization:, customer:, external_id: "acme-pro", purchase_order_number: "PO-2026-001") }

        it "answers the number its credit purchase invoice carries" do
          subject

          expect(json[:wallet_transaction][:purchase_order_number]).to eq("PO-2026-001")
          expect(customer.invoices.where(invoice_type: :credit_purchase).sole.purchase_order_number).to eq("PO-2026-001")
        end
      end
    end

    context "when the wallet is in a currency without subunits" do
      let(:currency) { "JPY" }
      let(:top_up_params) { super().merge(credit_amount: "100") }

      it "answers the credit with no fraction" do
        expect { subject }.to change { contract_wallet.reload.balance_cents }.by(100)

        expect(response).to have_http_status(:ok)
        expect(json[:wallet_transaction]).to include(
          currency: "JPY", credit_amount_cents: 100, credit_amount: "100", remaining_credit_amount_cents: 100, remaining_credit_amount: "100"
        )
      end
    end

    context "when the wallet code contains a dot" do
      let(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "ai.credits", currency:) }

      it "tops up that wallet" do
        expect { subject }.to change { contract_wallet.reload.balance_cents }.by(10_050)

        expect(response).to have_http_status(:ok)
        expect(json[:wallet_transaction][:wallet_code]).to eq("ai.credits")
      end
    end

    context "when an ended contract reuses the external id" do
      let(:ended_contract) do
        create(:contract, :terminated, organization:, customer:, external_id: "acme-pro", started_at: 2.months.ago)
      end

      before { ended_contract }

      it_behaves_like "a refused top-up"

      context "with the contract code" do
        let(:query_string) { "?contract_code=#{contract.code}" }

        it "tops up the wallet of that contract" do
          expect { subject }.to change { contract_wallet.reload.balance_cents }.by(10_050)

          expect(response).to have_http_status(:ok)
        end
      end
    end

    context "with an invalid request" do
      [
        ["credit_amount is missing", {credit_amount: :absent}, "credit_amount", "value_is_mandatory", {}],
        ["credit_amount is null", {credit_amount: nil}, "credit_amount", "value_is_mandatory", {}],
        ["credit_amount is a number", {credit_amount: 100}, "credit_amount", "value_is_invalid", {}],
        ["credit_amount has an exponent", {credit_amount: "1e2"}, "credit_amount", "value_is_invalid", {}],
        ["credit_amount is finer than cents", {credit_amount: "100.501"}, "credit_amount", "value_is_invalid", {}],
        ["credit_amount is zero", {credit_amount: "0"}, "credit_amount", "value_is_invalid", {}],
        ["credit_amount is negative", {credit_amount: "-1"}, "credit_amount", "value_is_invalid", {}],
        ["credit_amount is past the bigint range", {credit_amount: "99999999999999999999"}, "credit_amount", "value_is_invalid", {}],
        ["credit_amount is a cent past the bigint range", {credit_amount: "92233720368547758.08"}, "credit_amount", "value_is_invalid", {}],
        ["credit_amount is a list", {credit_amount: ["100.50"]}, "credit_amount", "value_is_invalid", {}],
        ["credit_amount is an object", {credit_amount: {value: "100.50"}}, "credit_amount", "value_is_invalid", {}],
        ["purchase_amount_cents is negative", {purchase_amount_cents: -1}, "purchase_amount_cents", "value_is_invalid", {}],
        ["purchase_amount_cents is fractional", {purchase_amount_cents: 1.5}, "purchase_amount_cents", "value_is_invalid", {}],
        ["purchase_amount_cents is a string", {purchase_amount_cents: "5000"}, "purchase_amount_cents", "value_is_invalid", {}],
        ["purchase_amount_cents is null", {purchase_amount_cents: nil}, "purchase_amount_cents", "value_is_invalid", {}],
        ["priority is 0", {priority: 0}, "priority", "value_is_invalid", {min: 1, max: 50}],
        ["priority is 51", {priority: 51}, "priority", "value_is_invalid", {min: 1, max: 50}],
        ["ignore_top_up_limits is not a boolean", {ignore_top_up_limits: "yes"}, "ignore_top_up_limits", "value_is_invalid", {}],
        ["invoice_requires_successful_payment is not a boolean", {invoice_requires_successful_payment: "no"},
          "invoice_requires_successful_payment", "value_is_invalid", {}],
        ["invoice_requires_successful_payment is a list", {invoice_requires_successful_payment: [true]},
          "invoice_requires_successful_payment", "value_is_invalid", {}],
        ["invoice_requires_successful_payment of a paid top-up is not a boolean",
          {purchase_amount_cents: 5000, invoice_requires_successful_payment: "no"},
          "invoice_requires_successful_payment", "value_is_invalid", {}],
        ["external_id is missing", {external_id: :absent}, "external_id", "value_is_mandatory", {}],
        ["external_id is null", {external_id: nil}, "external_id", "value_is_mandatory", {}],
        ["external_id is blank", {external_id: ""}, "external_id", "value_is_mandatory", {}],
        ["external_id is 256 characters", {external_id: "a" * 256}, "external_id", "value_is_too_long", {max_length: 255}],
        ["external_id is a number", {external_id: 1234}, "external_id", "value_is_invalid", {}],
        ["external_id is a list", {external_id: ["top-up-1"]}, "external_id", "value_is_invalid", {}],
        ["external_id is an object", {external_id: {id: "top-up-1"}}, "external_id", "value_is_invalid", {}],
        ["metadata is a string", {metadata: "PO-42"}, "metadata", "value_is_invalid", {}],
        ["metadata is a list", {metadata: [{po_number: "PO-42"}]}, "metadata", "value_is_invalid", {}],
        ["metadata has more than 50 keys", {metadata: (1..51).to_h { ["key_#{it}", "value"] }}, "metadata", "value_is_invalid", {}],
        ["metadata has a value that is not a string", {metadata: {po_number: 42}}, "metadata", "value_is_invalid", {}]
      ].each do |description, changes, field, error_code, meta|
        context "when #{description}" do
          let(:top_up_params) do
            absent = changes.select { |_, value| value == :absent }.keys
            super().merge(changes).except(*absent)
          end

          it_behaves_like "a refused top-up"

          it "returns a validation error on the field" do
            subject

            expect(response).to have_http_status(:unprocessable_content)
            expect(json).to eq(code: "validation_errors", details: [{code: error_code, field:, meta:}])
          end
        end
      end

      context "when credit_amount is finer than the currency allows" do
        let(:currency) { "JPY" }
        let(:top_up_params) { super().merge(credit_amount: "1.5") }

        it_behaves_like "a refused top-up"

        it "returns a validation error on the amount" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(code: "validation_errors", details: [{code: "value_is_invalid", field: "credit_amount", meta: {}}])
        end
      end
    end

    context "with top-up limits" do
      let(:top_up_min_amount_cents) { 1000 }
      let(:top_up_max_amount_cents) { 50_000 }

      [
        ["below the minimum", 999, "amount_below_minimum", {min: 1000}],
        ["free below the minimum", 0, "amount_below_minimum", {min: 1000}],
        ["above the maximum", 50_001, "amount_above_maximum", {max: 50_000}]
      ].each do |description, purchase_amount_cents, error_code, meta|
        context "when the purchase is #{description}" do
          let(:top_up_params) { super().merge(purchase_amount_cents:) }

          it_behaves_like "a refused top-up"

          it "returns a limit error on the purchase amount" do
            subject

            expect(response).to have_http_status(:unprocessable_content)
            expect(json).to eq(code: "validation_errors", details: [{code: error_code, field: "purchase_amount_cents", meta:}])
          end

          context "with ignore_top_up_limits" do
            let(:top_up_params) { super().merge(ignore_top_up_limits: true) }

            it "tops up the wallet" do
              expect { subject }.to change(contract_wallet.transactions, :count).by(1)

              expect(response).to have_http_status(:ok)
              expect(json[:wallet_transaction]).to include(purchase_amount_cents:, credit_amount_cents: 10_050, credit_amount: "100.50")
            end
          end
        end
      end

      context "when the purchase is on a bound" do
        let(:top_up_params) { super().merge(purchase_amount_cents: 1000) }

        it "tops up the wallet" do
          subject

          expect(response).to have_http_status(:ok)
          expect(json[:wallet_transaction]).to include(status: "pending", purchase_amount_cents: 1000)
        end
      end
    end

    context "with a null metadata" do
      let(:top_up_params) { super().merge(metadata: nil) }

      it "tops up the wallet without metadata" do
        expect { subject }.to not_change(Metadata::ItemMetadata, :count)

        expect(response).to have_http_status(:ok)
        expect(contract_wallet.transactions.sole.metadata).to be_nil
      end
    end

    [["1", 1], ["255", 255]].each do |description, length|
      context "when external_id is #{description} characters" do
        let(:top_up_external_id) { "k" * length }

        it "tops up the wallet" do
          expect { subject }.to change { contract_wallet.reload.balance_cents }.by(10_050)

          expect(response).to have_http_status(:ok)
        end
      end
    end

    context "when a non-top-up entry of the wallet holds the external id" do
      before do
        create(:catalog_wallet_transaction, :invoice_application, organization:, catalog_wallet: contract_wallet, external_id: top_up_external_id)
      end

      it_behaves_like "a refused top-up"

      it "returns a validation error on the external id" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "value_already_exists", field: "external_id", meta: {}}])
      end
    end

    [["missing", nil], ["a string", "100.50"], ["a list", [{credit_amount: "100.50"}]]].each do |description, root|
      context "when the wallet_transaction root is #{description}" do
        let(:request_body) { root.nil? ? {} : {wallet_transaction: root} }

        it_behaves_like "a refused top-up"

        it "returns a missing parameter error" do
          subject

          expect(response).to have_http_status(:bad_request)
          expect(json).to eq(code: "missing_parameter", details: [{code: "missing", field: "wallet_transaction", meta: {}}])
        end
      end
    end

    context "when the top-up is retried" do
      before { post_with_token(organization, path, request_body) }

      let!(:first_body) { response.body }

      it "answers the first entry again and writes nothing" do
        expect { post_with_token(organization, path, request_body) }
          .to not_change(CatalogWalletTransaction, :count)
          .and not_change { contract_wallet.reload.balance_cents }

        expect(response).to have_http_status(:ok)
        expect(response.body).to eq(first_body)
        expect(json[:wallet_transaction]).not_to have_key(:replayed)
      end

      context "with a paid top-up" do
        let(:top_up_params) { super().merge(credit_amount: "100.00", purchase_amount_cents: 5000) }
        let(:first_entry) { contract_wallet.transactions.sole }

        it "answers the pending entry again and writes nothing" do
          expect { post_with_token(organization, path, request_body) }
            .to not_change(CatalogWalletTransaction, :count)
            .and not_change(Invoice, :count)
            .and not_change(Fee, :count)
            .and not_change { contract_wallet.reload.balance_cents }

          expect(response).to have_http_status(:ok)
          expect(json[:wallet_transaction]).to include(lago_id: first_entry.id, status: "pending", lago_invoice_id: nil)
          expect(first_entry.invoice_id).to be_present
        end

        context "with another invoice_requires_successful_payment" do
          let(:top_up_params) { super().merge(invoice_requires_successful_payment: false) }
          let(:retry_body) { {wallet_transaction: top_up_params.merge(invoice_requires_successful_payment: true)} }

          it "refuses the external id and writes nothing" do
            expect { post_with_token(organization, path, retry_body) }
              .to not_change(CatalogWalletTransaction, :count)
              .and not_change(Invoice, :count)

            expect(response).to have_http_status(:unprocessable_content)
            expect(json).to eq(code: "validation_errors", details: [{code: "value_already_exists", field: "external_id", meta: {}}])
          end
        end
      end

      context "with metadata" do
        let(:top_up_params) { super().merge(metadata: {po_number: "PO-42", cost_center: "rnd"}) }

        context "with the same metadata in another key order" do
          let(:retry_body) { {wallet_transaction: top_up_params.merge(metadata: {cost_center: "rnd", po_number: "PO-42"})} }

          it "answers the first entry again and writes nothing" do
            expect { post_with_token(organization, path, retry_body) }
              .to not_change(CatalogWalletTransaction, :count)
              .and not_change(Metadata::ItemMetadata, :count)

            expect(response).to have_http_status(:ok)
            expect(response.body).to eq(first_body)
          end
        end

        context "with other metadata" do
          let(:retry_body) { {wallet_transaction: top_up_params.merge(metadata: {po_number: "PO-43", cost_center: "rnd"})} }

          it "refuses the external id and writes nothing" do
            expect { post_with_token(organization, path, retry_body) }
              .to not_change(CatalogWalletTransaction, :count)
              .and not_change(Metadata::ItemMetadata, :count)

            expect(response).to have_http_status(:unprocessable_content)
            expect(json).to eq(code: "validation_errors", details: [{code: "value_already_exists", field: "external_id", meta: {}}])
          end
        end
      end

      context "with another payload" do
        let(:retry_body) { {wallet_transaction: top_up_params.merge(credit_amount: "200.00")} }

        it "refuses the external id and writes nothing" do
          expect { post_with_token(organization, path, retry_body) }
            .to not_change(CatalogWalletTransaction, :count)
            .and not_change { contract_wallet.reload.balance_cents }

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(
            code: "validation_errors",
            details: [{code: "value_already_exists", field: "external_id", meta: {}}]
          )
        end
      end
    end

    %i[draft pending terminated canceled].each do |status|
      context "when the contract is #{status}" do
        let(:contract) { create(:contract, status, organization:, customer:, external_id: "acme-pro") }

        it_behaves_like "a refused top-up"

        it "returns a forbidden error" do
          subject

          expect(response).to have_http_status(:forbidden)
          expect(json).to eq(code: "contract_not_active", details: [])
        end
      end
    end

    context "when the customer's wallets stay locked" do
      before { allow(Customers::LockService).to receive(:call).and_raise(BaseLockService::FailedToAcquireLock) }

      it_behaves_like "a refused top-up"

      it "returns a concurrency conflict" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:details]).to match([hash_including(code: "concurrency_conflict", field: "base")])
      end
    end

    context "when the API log is produced", :capture_kafka_messages do
      include_context "with API log infrastructure"

      it "logs the external id as sent" do
        subject

        expect(api_log_payload["request_body"]["wallet_transaction"]).to include(
          "credit_amount" => "100.50", "external_id" => top_up_external_id
        )
      end
    end
  end

  describe "POST /api/v2/contracts/:external_id/wallets/:wallet_code/transactions/:id/void" do
    subject { post_with_token(organization, path, request_body) }

    let(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "ai_credits", currency: "USD", balance_cents: 7_500) }
    let(:entry_id) { wallet_transaction.id }
    let(:path) { "/api/v2/contracts/#{external_id}/wallets/#{wallet_code}/transactions/#{entry_id}/void" }
    let(:void_params) { {credit_amount: "25", external_id: "void-42"} }
    let(:request_body) { {wallet_transaction: void_params} }

    before { wallet_transaction }

    include_examples "requires API permission", "contract_wallet", "write"
    include_examples "requires the catalog_wallets flag"
    include_examples "requires the contract wallet"

    it "voids the amount from the entry" do
      subject

      expect(response).to have_http_status(:ok)
      expect(json[:wallet_transaction].keys).to eq(keys)
      expect(json[:wallet_transaction]).to include(
        external_id: "void-42",
        lago_wallet_id: contract_wallet.id,
        direction: "outbound",
        status: "settled",
        reason: "void",
        invoice_requires_successful_payment: nil,
        credit_amount_cents: 2_500,
        credit_amount: "25.00"
      )
      expect(wallet_transaction.reload.remaining_credit_amount_cents).to eq(7_500 - 2_500)
      expect(contract_wallet.reload.balance_cents).to eq(7_500 - 2_500)
    end

    context "without an amount" do
      let(:void_params) { {external_id: "void-42"} }

      it "voids what the entry has left" do
        subject

        expect(response).to have_http_status(:ok)
        expect(json[:wallet_transaction]).to include(credit_amount_cents: 7_500)
        expect(wallet_transaction.reload.remaining_credit_amount_cents).to eq(0)
      end

      context "when the entry has nothing left" do
        let(:wallet_transaction) do
          create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, credit_amount_cents: 10_000,
            remaining_credit_amount_cents: 0)
        end

        it "refuses it" do
          expect { subject }.not_to change(CatalogWalletTransaction, :count)

          expect(response).to have_http_status(:forbidden)
          expect(json).to eq(code: "wallet_transaction_empty", details: [])
        end
      end
    end

    context "when the request is retried" do
      before { post_with_token(organization, path, request_body) }

      it "returns the first void and voids nothing more" do
        first_void_id = json[:wallet_transaction][:lago_id]

        expect { subject }.not_to change(CatalogWalletTransaction, :count)

        expect(response).to have_http_status(:ok)
        expect(json[:wallet_transaction]).to include(lago_id: first_void_id, credit_amount_cents: 2_500)
        expect(contract_wallet.transactions.outbound.count).to eq(1)
        expect(wallet_transaction.reload.remaining_credit_amount_cents).to eq(7_500 - 2_500)
      end
    end

    context "with more than the entry has left" do
      let(:void_params) { {credit_amount: "75.01", external_id: "void-42"} }

      it "refuses it" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "exceeds_remaining_credit", field: "credit_amount", meta: {}}])
        expect(wallet_transaction.reload.remaining_credit_amount_cents).to eq(7_500)
      end
    end

    context "with an invalid request" do
      [
        ["credit_amount is null", {credit_amount: nil}, "credit_amount", "value_is_mandatory", {}],
        ["credit_amount is a number", {credit_amount: 25}, "credit_amount", "value_is_invalid", {}],
        ["external_id is missing", {external_id: :absent}, "external_id", "value_is_mandatory", {}],
        ["external_id is blank", {external_id: ""}, "external_id", "value_is_mandatory", {}],
        ["external_id is 256 characters", {external_id: "a" * 256}, "external_id", "value_is_too_long", {max_length: 255}],
        ["external_id is a list", {external_id: ["void-42"]}, "external_id", "value_is_invalid", {}]
      ].each do |description, changes, field, error_code, meta|
        context "when #{description}" do
          let(:void_params) do
            absent = changes.select { |_, value| value == :absent }.keys
            super().merge(changes).except(*absent)
          end

          it "returns a validation error and leaves the entry alone" do
            subject

            expect(response).to have_http_status(:unprocessable_content)
            expect(json).to eq(code: "validation_errors", details: [{code: error_code, field:, meta:}])
            expect(wallet_transaction.reload.remaining_credit_amount_cents).to eq(7_500)
          end
        end
      end
    end

    context "when the customer's wallets stay locked" do
      before { allow(Customers::LockService).to receive(:call).and_raise(BaseLockService::FailedToAcquireLock) }

      it "returns a concurrency conflict and leaves the entry alone" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "concurrency_conflict", field: "base", meta: {}}])
        expect(wallet_transaction.reload.remaining_credit_amount_cents).to eq(7_500)
      end
    end

    context "with a pending entry" do
      let(:wallet_transaction) do
        create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: contract_wallet, credit_amount_cents: 10_000,
          remaining_credit_amount_cents: 0)
      end

      it "refuses it" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json).to eq(code: "wallet_transaction_not_spendable", details: [])
      end
    end

    context "with a terminated wallet" do
      before { contract_wallet.update!(terminated_at: Time.current) }

      it "refuses it" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json).to eq(code: "wallet_terminated", details: [])
        expect(wallet_transaction.reload.remaining_credit_amount_cents).to eq(7_500)
      end
    end

    context "with an entry of another wallet" do
      let(:entry_id) do
        other_wallet = create(:catalog_wallet, organization:, customer:, contract:, code: "other_credits", currency: "USD")
        create(:catalog_wallet_transaction, organization:, catalog_wallet: other_wallet).id
      end

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("wallet_transaction")
      end
    end

    context "without the wallet_transaction root" do
      let(:request_body) { {} }

      it "returns a bad request" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json).to eq(code: "missing_parameter", details: [{code: "missing", field: "wallet_transaction", meta: {}}])
      end
    end
  end
end
