# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::ContractWalletTransactions::TopUp do
  subject(:execution) { top_up(input) }

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:customer) { create(:customer, organization:, currency: "USD") }

  let(:required_permission) { "contracts:update" }
  let(:contract) { create(:contract, organization:, customer:) }
  let(:contract_wallet) do
    create(:catalog_wallet, organization:, customer:, contract:, code: "ai_credits", currency: "USD", balance_cents: 2_000,
      top_up_min_amount_cents:, top_up_max_amount_cents:)
  end
  let(:top_up_min_amount_cents) { nil }
  let(:top_up_max_amount_cents) { nil }
  let(:contract_wallet_id) { contract_wallet.id }
  let(:input) { {contractWalletId: contract_wallet_id, externalId: "top-up-42", creditAmount: "100.00", purchaseAmountCents: 5_000} }
  let(:mutation) do
    <<~GQL
      mutation($input: TopUpContractWalletInput!) {
        topUpContractWallet(input: $input) {
          id externalId walletId direction status reason priority
          purchaseAmountCents invoiceRequiresSuccessfulPayment creditAmountCents creditAmount remainingCreditAmountCents
          metadata { key value }
        }
      }
    GQL
  end

  def top_up(input)
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {input:}
    )
  end

  def credit_purchase_invoices
    customer.invoices.where(invoice_type: :credit_purchase)
  end

  def expect_forbidden_code(code)
    expect(execution["errors"].first["extensions"]).to eq("status" => 403, "code" => code)
  end

  def expect_validation_error(field, code)
    expect(execution["errors"].first["extensions"]).to eq(
      "status" => 422, "code" => "unprocessable_entity", "details" => {field => [code]}
    )
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:update"

  it "returns a pending top-up entry and opens its credit purchase invoice, leaving the balance alone" do
    expect { execution }.not_to change { contract_wallet.reload.balance_cents }

    entry = contract_wallet.transactions.sole
    expect(execution["data"]["topUpContractWallet"]).to eq(
      "id" => entry.id,
      "externalId" => "top-up-42",
      "walletId" => contract_wallet.id,
      "direction" => "inbound",
      "status" => "pending",
      "reason" => "top_up",
      "priority" => 50,
      "purchaseAmountCents" => "5000",
      "invoiceRequiresSuccessfulPayment" => false,
      "creditAmountCents" => "10000", # 100.00 credits * 100
      "creditAmount" => "100.00",
      "remainingCreditAmountCents" => "0",
      "metadata" => nil
    )

    invoice = credit_purchase_invoices.sole
    expect(entry.invoice).to eq(invoice)
    expect(invoice).to have_attributes(total_amount_cents: 5_000, currency: "USD")
    fee = invoice.fees.sole
    expect(fee).to have_attributes(
      fee_type: "credit_purchase", amount_cents: 5_000, units: 100, unit_amount_cents: 50 # 5000 cents / 100 credits
    )
    expect(run_graphql_field("Fee.contractWalletTransaction", fee)).to eq(entry)
    # Omitted, the invoice is finalized before the payment, as REST does.
    expect(Invoices::FinalizeCreditPurchaseJob).to have_been_enqueued.with(invoice)
  end

  [[nil, false], [false, false], [true, true]].each do |sent, returned|
    context "with invoiceRequiresSuccessfulPayment #{sent.inspect}" do
      let(:input) { super().merge(invoiceRequiresSuccessfulPayment: sent) }

      it "returns #{returned} and #{returned ? "waits for the payment to finalize" : "finalizes"} the invoice" do
        expect(execution["data"]["topUpContractWallet"]).to include(
          "status" => "pending", "invoiceRequiresSuccessfulPayment" => returned
        )

        invoice = credit_purchase_invoices.sole
        if returned
          expect(Invoices::FinalizeCreditPurchaseJob).not_to have_been_enqueued
        else
          expect(Invoices::FinalizeCreditPurchaseJob).to have_been_enqueued.with(invoice)
        end
      end

      context "with a free top-up" do
        let(:input) { super().merge(purchaseAmountCents: 0) }

        it "returns null, as a free top-up has no invoice" do
          expect(execution["data"]["topUpContractWallet"]).to include(
            "status" => "settled", "invoiceRequiresSuccessfulPayment" => nil
          )
        end
      end
    end
  end

  [["is 0", {purchaseAmountCents: 0}], ["is omitted", {}]].each do |description, purchase|
    context "when the purchase amount #{description}" do
      let(:input) { {contractWalletId: contract_wallet_id, externalId: "top-up-42", creditAmount: "100.00", **purchase} }

      it "settles the entry into the wallet without an invoice" do
        expect { execution }
          .to change { contract_wallet.reload.balance_cents }.by(10_000) # 100.00 credits * 100
          .and not_change(Invoice, :count)

        expect(execution["data"]["topUpContractWallet"]).to include(
          "status" => "settled", "purchaseAmountCents" => "0", "invoiceRequiresSuccessfulPayment" => nil,
          "creditAmountCents" => "10000", "remainingCreditAmountCents" => "10000"
        )
      end
    end
  end

  context "with a priority and metadata" do
    let(:input) { super().merge(priority: 10, metadata: [{key: "po_number", value: "PO-42"}]) }

    it "keeps them on the entry" do
      expect(execution["data"]["topUpContractWallet"]).to include(
        "priority" => 10, "metadata" => [{"key" => "po_number", "value" => "PO-42"}]
      )
      expect(contract_wallet.transactions.sole.metadata.value).to eq("po_number" => "PO-42")
    end
  end

  context "when the same input is sent twice" do
    let(:first_id) { top_up(input)["data"]["topUpContractWallet"]["id"] }

    before { first_id }

    it "returns the first entry without a second invoice" do
      expect { execution }.not_to change(CatalogWalletTransaction, :count)

      expect(execution["data"]["topUpContractWallet"]["id"]).to eq(first_id)
      expect(credit_purchase_invoices.count).to eq(1)
    end

    context "with another credit amount" do
      let(:retry_input) { input.merge(creditAmount: "200.00") }

      it "returns value_already_exists on externalId and writes nothing" do
        result = nil
        expect { result = top_up(retry_input) }.not_to change(CatalogWalletTransaction, :count)

        expect(result["errors"].first["extensions"]).to eq(
          "status" => 422, "code" => "unprocessable_entity", "details" => {"externalId" => ["value_already_exists"]}
        )
        expect(credit_purchase_invoices.count).to eq(1)
      end
    end
  end

  %i[draft pending terminated canceled].each do |status|
    context "when the contract is #{status}" do
      let(:contract) { create(:contract, status, organization:, customer:) }

      it "returns contract_not_active and writes nothing" do
        expect { execution }.not_to change(CatalogWalletTransaction, :count)

        expect_forbidden_code("contract_not_active")
      end
    end
  end

  context "when the contract is past its billing end" do
    let(:contract) { create(:contract, organization:, customer:, started_at: 1.month.ago, ended_at: 1.hour.ago) }

    it "returns contract_not_active and writes nothing" do
      expect { execution }.not_to change(CatalogWalletTransaction, :count)

      expect_forbidden_code("contract_not_active")
    end
  end

  context "when the purchase is under the wallet's minimum" do
    let(:top_up_min_amount_cents) { 5_001 }

    it "returns amount_below_minimum on purchaseAmountCents, without meta" do
      expect { execution }.not_to change(CatalogWalletTransaction, :count)

      expect_validation_error("purchaseAmountCents", "amount_below_minimum")
    end

    context "with ignoreTopUpLimits" do
      let(:input) { super().merge(ignoreTopUpLimits: true) }

      it "tops up the wallet" do
        expect(execution["data"]["topUpContractWallet"]).to include("status" => "pending", "purchaseAmountCents" => "5000")
      end
    end
  end

  context "when the purchase is over the wallet's maximum" do
    let(:top_up_max_amount_cents) { 4_999 }

    it "returns amount_above_maximum on purchaseAmountCents, without meta" do
      expect { execution }.not_to change(CatalogWalletTransaction, :count)

      expect_validation_error("purchaseAmountCents", "amount_above_maximum")
    end

    context "with ignoreTopUpLimits" do
      let(:input) { super().merge(ignoreTopUpLimits: true) }

      it "tops up the wallet" do
        expect(execution["data"]["topUpContractWallet"]).to include("status" => "pending", "purchaseAmountCents" => "5000")
      end
    end
  end

  context "when the purchase amount is an explicit null" do
    let(:input) { super().merge(purchaseAmountCents: nil) }

    it "returns value_is_invalid on purchaseAmountCents, as REST" do
      expect { execution }.not_to change(CatalogWalletTransaction, :count)

      expect_validation_error("purchaseAmountCents", "value_is_invalid")
    end
  end

  context "when the wallet does not exist" do
    let(:contract_wallet_id) { SecureRandom.uuid }

    it "returns a not found error" do
      expect_not_found(execution, details: {contractWallet: ["not_found"]})
    end
  end

  context "when the wallet belongs to another organization" do
    let(:other_wallet) { create(:catalog_wallet) }
    let(:contract_wallet_id) { other_wallet.id }

    it "returns a not found error and writes nothing" do
      expect { execution }.not_to change(CatalogWalletTransaction, :count)

      expect_not_found(execution, details: {contractWallet: ["not_found"]})
      expect(other_wallet.reload.balance_cents).to eq(0)
    end
  end

  context "when the wallet is deleted" do
    let(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, deleted_at: Time.current) }

    it "returns a not found error" do
      expect_not_found(execution, details: {contractWallet: ["not_found"]})
    end
  end

  context "when the organization is not on catalog wallets" do
    before { organization.update!(feature_flags: %w[product_catalog]) }

    it "returns a feature unavailable error and writes nothing" do
      expect { execution }.not_to change(CatalogWalletTransaction, :count)

      expect_forbidden_code("feature_unavailable")
    end
  end

  context "when the organization is not on the product catalog" do
    before { organization.update!(feature_flags: %w[catalog_wallets]) }

    it "returns a feature unavailable error and writes nothing" do
      expect { execution }.not_to change(CatalogWalletTransaction, :count)

      expect_forbidden_code("feature_unavailable")
    end
  end
end
