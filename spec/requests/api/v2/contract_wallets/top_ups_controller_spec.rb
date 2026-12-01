# frozen_string_literal: true

require "rails_helper"

describe Api::V2::ContractWallets::TopUpsController do
  subject { post_with_token(organization, path, request_body) }

  let(:organization) { create(:organization, feature_flags:) }
  let(:feature_flags) { %w[product_catalog catalog_wallets] }
  let(:currency) { "USD" }
  let(:customer) { create(:customer, organization:, external_id: "acme", currency:) }
  let(:contract) { create(:contract, organization:, customer:, external_id: "acme-pro") }
  let(:contract_wallet) do
    create(:catalog_wallet, organization:, customer:, contract:, code: "ai_credits", currency:, balance_cents: 2_000,
      top_up_min_amount_cents:, top_up_max_amount_cents:)
  end
  let(:other_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "other_credits", currency:, balance_cents: 3_000) }
  let(:top_up_min_amount_cents) { nil }
  let(:top_up_max_amount_cents) { nil }
  let(:external_id) { contract.external_id }
  let(:wallet_code) { contract_wallet.code }
  let(:query_string) { "" }
  let(:path) { "/api/v2/contracts/#{external_id}/wallets/#{wallet_code}/top_up#{query_string}" }
  let(:idempotency_key) { "top-up-0123456789abcdef" }
  let(:top_up_params) { {credit_amount: "100.50", idempotency_key:} }
  let(:request_body) { {wallet_transaction: top_up_params} }
  let(:keys) do
    %i[
      lago_id lago_wallet_id wallet_code lago_invoice_id lago_credit_allocation_id credit_allocation_code direction status reason
      allocation_type currency purchase_amount_cents credit_amount_cents remaining_credit_amount_cents priority settled_at failed_at
      created_at updated_at
    ]
  end

  before do
    contract_wallet
    other_wallet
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

    context "when the organization is not on the product catalog", product_catalog: false do
      let(:feature_flags) { %w[catalog_wallets] }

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

      context "without the wallet_transaction root" do
        let(:request_body) { {} }

        it "looks the wallet up before reading the body" do
          subject

          expect(response).to be_v2_not_found_error("contract_wallet")
        end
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
        create(:catalog_wallet, organization:, customer:, contract:, code: "ai_credits", currency:, deleted_at: Time.current)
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
      let(:other_wallet) { nil }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("contract_wallet")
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

  describe "POST /api/v2/contracts/:external_id/wallets/:code/top_up" do
    include_examples "requires API permission", "contract_wallet", "write"
    include_examples "requires the catalog_wallets flag"
    include_examples "requires the contract wallet"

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
        purchase_amount_cents: 0,
        credit_amount_cents: 10_050,
        remaining_credit_amount_cents: 10_050,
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

    context "with fields the endpoint does not take" do
      let(:top_up_params) { super().merge(expiration: "2027-01-01", name: "Bonus") }

      it "ignores them" do
        subject

        expect(response).to have_http_status(:ok)
        expect(json[:wallet_transaction]).to include(status: "settled", credit_amount_cents: 10_050)
      end
    end

    context "with a purchase amount" do
      let(:top_up_params) { super().merge(credit_amount: "100.00", purchase_amount_cents: 5000) }

      it "answers a pending entry with its credit purchase invoice" do
        expect { subject }
          .to change(customer.invoices.where(invoice_type: :credit_purchase), :count).by(1)
          .and not_change { contract_wallet.reload.balance_cents }

        expect(response).to have_http_status(:ok)
        expect(json[:wallet_transaction]).to include(
          status: "pending",
          purchase_amount_cents: 5000,
          credit_amount_cents: 10_000,
          settled_at: nil,
          lago_invoice_id: customer.invoices.where(invoice_type: :credit_purchase).sole.id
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

      it "asks for the contract code" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "value_is_mandatory", field: "contract_code", meta: {}}])
      end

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
        ["idempotency_key is missing", {idempotency_key: :absent}, "idempotency_key", "value_is_mandatory", {}],
        ["idempotency_key is null", {idempotency_key: nil}, "idempotency_key", "value_is_mandatory", {}],
        ["idempotency_key is blank", {idempotency_key: ""}, "idempotency_key", "value_is_mandatory", {}],
        ["idempotency_key is 15 characters", {idempotency_key: "a" * 15}, "idempotency_key", "value_is_invalid", {}],
        ["idempotency_key is 129 characters", {idempotency_key: "a" * 129}, "idempotency_key", "value_is_invalid", {}],
        ["idempotency_key is not ASCII", {idempotency_key: "top-up-0123456789abcdé"}, "idempotency_key", "value_is_invalid", {}]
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
              expect(json[:wallet_transaction]).to include(purchase_amount_cents:, credit_amount_cents: 10_050)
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

    [["16", 16], ["128", 128]].each do |description, length|
      context "when idempotency_key is #{description} characters" do
        let(:idempotency_key) { "k" * length }

        it "tops up the wallet" do
          expect { subject }.to change { contract_wallet.reload.balance_cents }.by(10_050)

          expect(response).to have_http_status(:ok)
        end
      end
    end

    context "when a non-top-up entry of the wallet holds the key" do
      before do
        create(:catalog_wallet_transaction, :invoice_application, organization:, catalog_wallet: contract_wallet, idempotency_key:)
      end

      it_behaves_like "a refused top-up"

      it "returns a validation error on the key" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "already_exists", field: "idempotency_key", meta: {}}])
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
          expect(json[:wallet_transaction]).to include(lago_id: first_entry.id, status: "pending", lago_invoice_id: first_entry.invoice_id)
          expect(first_entry.invoice_id).to be_present
        end
      end

      context "with another payload" do
        let(:retry_body) { {wallet_transaction: top_up_params.merge(credit_amount: "200.00")} }

        it "refuses the key and writes nothing" do
          expect { post_with_token(organization, path, retry_body) }
            .to not_change(CatalogWalletTransaction, :count)
            .and not_change { contract_wallet.reload.balance_cents }

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(
            code: "validation_errors",
            details: [{code: "used_for_another_request", field: "idempotency_key", meta: {}}]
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

      it "filters the idempotency key out of the logged params" do
        subject

        expect(api_log_payload["request_body"]["wallet_transaction"]).to include(
          "credit_amount" => "100.50", "idempotency_key" => "[FILTERED]"
        )
      end
    end
  end
end
