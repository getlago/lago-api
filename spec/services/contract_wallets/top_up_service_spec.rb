# frozen_string_literal: true

require "rails_helper"

describe ContractWallets::TopUpService do
  subject(:result) { described_class.call(contract_wallet:, params:) }

  let(:currency) { "USD" }
  let(:catalog_plan) { nil }
  let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }
  let(:contract_wallet) do
    create(:catalog_wallet, organization:, customer:, contract:, currency:, top_up_min_amount_cents:, top_up_max_amount_cents:)
  end
  let(:top_up_min_amount_cents) { nil }
  let(:top_up_max_amount_cents) { nil }
  let(:params) { {credit_amount: "100.50", external_id:} }
  let(:external_id) { "top-up-0123456789abcdef" }

  def digest_of(credit_amount_cents:, purchase_amount_cents: 0, priority: 50, ignore_top_up_limits: false, metadata: nil, **setting)
    Digest::SHA256.hexdigest({credit_amount_cents:, purchase_amount_cents:, priority:, ignore_top_up_limits:, metadata:, **setting}.to_json)
  end

  def race(&block)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection(&block)
    rescue => e
      e
    end
  end

  context "with one request at a time" do
    let_it_be(:organization) { create(:organization, feature_flags: %w[catalog_wallets]) }
    let_it_be(:customer) { create(:customer, organization:, currency: "USD") }

    let(:other_wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency:, balance_cents: 3_000) }

    before do
      contract_wallet
      other_wallet
    end

    shared_examples "a refused top-up" do
      it "writes nothing" do
        expect { result }
          .to not_change(CatalogWalletTransaction, :count)
          .and not_change(Invoice, :count)
          .and not_change(Fee, :count)
          .and not_change { contract_wallet.reload.balance_cents }

        expect(result).to be_failure
      end
    end

    shared_examples "an invalid top-up" do |field, error_code, meta = nil|
      it_behaves_like "a refused top-up"

      it "names the field" do
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages).to eq({field => [error_code]})
        expect(result.error.meta).to eq(meta ? {field => meta} : {})
      end
    end

    shared_examples "an accepted top-up" do
      it "writes the entry" do
        expect { result }.to change(CatalogWalletTransaction, :count).by(1)
        expect(result).to be_success
      end
    end

    context "with a free top-up" do
      it "settles the entry at once" do
        freeze_time do
          expect(result).to be_success
          expect(result.wallet_transaction).to have_attributes(
            organization_id: organization.id,
            catalog_wallet_id: contract_wallet.id,
            direction: "inbound",
            status: "settled",
            settled_at: Time.current,
            reason: "top_up",
            credit_amount_cents: 10_050,
            remaining_credit_amount_cents: 10_050,
            purchase_amount_cents: 0,
            priority: 50,
            external_id:,
            request_digest: digest_of(credit_amount_cents: 10_050),
            invoice_id: nil,
            invoice_requires_successful_payment: nil,
            allocation_type: nil,
            credit_allocation_id: nil
          )
          expect(result.replayed).to be(false)
        end
      end

      it "raises the wallet's balance only" do
        expect { result }
          .to change { contract_wallet.reload.balance_cents }.by(10_050)
          .and not_change { other_wallet.reload.balance_cents }
          .and not_change(Invoice, :count)
      end

      it "enqueues the contract's wallet refresh once the transaction commits" do
        ApplicationRecord.transaction do
          result

          expect(CatalogWallets::RefreshJob).not_to have_been_enqueued
        end

        expect(CatalogWallets::RefreshJob).to have_been_enqueued.with(contract, wallet_ids: [contract_wallet.id]).once
      end

      it "locks the contract, then the customer, then the wallet" do
        statements = capture_sql { result }
        positions = [
          statements.index { it.match?(/FROM "contracts".*FOR NO KEY UPDATE/) },
          statements.index { it.match?(/pg_\w*advisory_xact_lock/) },
          statements.index { it.match?(/FROM "catalog_wallets".*FOR NO KEY UPDATE/) }
        ]

        expect(positions).to all(be_an(Integer))
        expect(positions).to eq(positions.sort)
      end

      context "with a priority" do
        let(:params) { {credit_amount: "100.50", priority: 1, external_id:} }

        it "keeps it on the entry" do
          expect(result.wallet_transaction.priority).to eq(1)
        end
      end

      context "with a null priority" do
        let(:params) { {credit_amount: "100.50", priority: nil, external_id:} }

        it "uses the lowest priority" do
          expect(result.wallet_transaction.priority).to eq(CatalogWalletSettings::LOWEST_PRIORITY)
        end
      end

      context "with a zero purchase amount" do
        let(:params) { {credit_amount: "100.50", purchase_amount_cents: 0, external_id:} }

        it "settles the entry at once" do
          expect(result.wallet_transaction).to have_attributes(status: "settled", purchase_amount_cents: 0)
        end
      end

      [nil, false, true, "true"].each do |invoice_requires_successful_payment|
        context "with an invoice_requires_successful_payment of #{invoice_requires_successful_payment.inspect}" do
          let(:params) { {credit_amount: "100.50", invoice_requires_successful_payment:, external_id:} }

          it "ignores it" do
            expect(result.wallet_transaction).to have_attributes(
              status: "settled",
              invoice_requires_successful_payment: nil,
              request_digest: digest_of(credit_amount_cents: 10_050)
            )
          end
        end
      end
    end

    context "with metadata" do
      let(:params) { {credit_amount: "100.50", external_id:, metadata: {"po_number" => "PO-42", "cost_center" => nil}} }

      it "stores it with the entry" do
        expect(result).to be_success
        expect(result.wallet_transaction.metadata).to have_attributes(
          organization_id: organization.id,
          value: {"po_number" => "PO-42", "cost_center" => nil}
        )
      end

      it "keeps it in the request digest, keys sorted" do
        expect(result.wallet_transaction.request_digest)
          .to eq(digest_of(credit_amount_cents: 10_050, metadata: {"cost_center" => nil, "po_number" => "PO-42"}))
      end

      context "with a paid top-up" do
        let(:params) { {credit_amount: "100.00", purchase_amount_cents: 5_000, external_id:, metadata: {"po_number" => "PO-42"}} }

        it "stores it with the pending entry" do
          expect(result.wallet_transaction).to have_attributes(status: "pending", invoice_id: be_present)
          expect(result.wallet_transaction.metadata.value).to eq({"po_number" => "PO-42"})
        end
      end

      context "with an empty object" do
        let(:params) { {credit_amount: "100.50", external_id:, metadata: {}} }

        it "stores it empty" do
          expect(result.wallet_transaction.metadata.value).to eq({})
          expect(result.wallet_transaction.request_digest).to eq(digest_of(credit_amount_cents: 10_050, metadata: {}))
        end
      end
    end

    context "without metadata" do
      before { allow(Metadata::UpdateItemService).to receive(:call).and_call_original }

      it "stores none" do
        expect { result }.not_to change(Metadata::ItemMetadata, :count)
        expect(result.wallet_transaction.metadata).to be_nil
        expect(Metadata::UpdateItemService).not_to have_received(:call)
      end
    end

    context "with a null metadata" do
      let(:params) { {credit_amount: "100.50", external_id:, metadata: nil} }

      before { allow(Metadata::UpdateItemService).to receive(:call).and_call_original }

      it "stores none, as if it were absent" do
        expect { result }.not_to change(Metadata::ItemMetadata, :count)
        expect(result.wallet_transaction.request_digest).to eq(digest_of(credit_amount_cents: 10_050))
        expect(Metadata::UpdateItemService).not_to have_received(:call)
      end
    end

    {
      "a list" => [{"po_number" => "PO-42"}],
      "a string" => "PO-42",
      "an Integer" => 42
    }.each do |label, metadata|
      context "with a metadata of #{label}" do
        let(:params) { {credit_amount: "100.50", external_id:, metadata:} }

        it_behaves_like "an invalid top-up", :metadata, "value_is_invalid"

        it "stores no metadata" do
          expect { result }.not_to change(Metadata::ItemMetadata, :count)
        end
      end
    end

    context "with metadata the metadata record refuses" do
      let(:metadata) { (1..51).to_h { ["key_#{it}", "value"] } }
      let(:params) { {credit_amount: "100.00", purchase_amount_cents: 5_000, external_id:, metadata:} }

      it_behaves_like "an invalid top-up", :metadata, "value_is_invalid"

      it "stores no metadata" do
        expect { result }.not_to change(Metadata::ItemMetadata, :count)
      end

      context "with a free top-up" do
        let(:params) { {credit_amount: "100.50", external_id:, metadata:} }

        it_behaves_like "an invalid top-up", :metadata, "value_is_invalid"
      end
    end

    context "with a wallet in another currency than the customer's" do
      let(:currency) { "JPY" }
      let(:catalog_plan) { create(:catalog_plan, organization:, currency:) }
      let(:params) { {credit_amount: "100", external_id:} }

      it "reads the amount in the wallet's currency" do
        expect(result).to be_success
        expect(result.wallet_transaction.credit_amount_cents).to eq(100)
        expect(contract_wallet.reload.balance_cents).to eq(100)
      end

      context "with a fraction of a yen" do
        let(:params) { {credit_amount: "100.50", external_id:} }

        it "refuses the amount" do
          expect(result).not_to be_success
          expect(result.error.messages).to eq(credit_amount: ["value_is_invalid"])
        end
      end
    end

    context "with a paid top-up" do
      let(:params) { {credit_amount: "100.00", purchase_amount_cents: 5_000, external_id:} }

      it "leaves the entry pending with its purchase invoice" do
        expect(result).to be_success
        expect(result.wallet_transaction).to have_attributes(
          direction: "inbound",
          status: "pending",
          settled_at: nil,
          reason: "top_up",
          credit_amount_cents: 10_000,
          purchase_amount_cents: 5_000,
          remaining_credit_amount_cents: 0,
          priority: 50,
          external_id:,
          request_digest: digest_of(credit_amount_cents: 10_000, purchase_amount_cents: 5_000),
          invoice_requires_successful_payment: false
        )
        expect(result.replayed).to be(false)
      end

      it "finalizes the invoice without waiting for the payment" do
        expect { result }.to have_enqueued_job(Invoices::FinalizeCreditPurchaseJob).once
      end

      [nil, false, "false"].each do |invoice_requires_successful_payment|
        context "with an invoice_requires_successful_payment of #{invoice_requires_successful_payment.inspect}" do
          let(:params) { super().merge(invoice_requires_successful_payment:) }

          it "stores false, as without the field" do
            expect(result.wallet_transaction).to have_attributes(
              invoice_requires_successful_payment: false,
              request_digest: digest_of(credit_amount_cents: 10_000, purchase_amount_cents: 5_000)
            )
          end
        end
      end

      [true, "true"].each do |invoice_requires_successful_payment|
        context "with an invoice_requires_successful_payment of #{invoice_requires_successful_payment.inspect}" do
          let(:params) { super().merge(invoice_requires_successful_payment:) }

          it "stores true and leaves the invoice open" do
            expect { result }.not_to have_enqueued_job(Invoices::FinalizeCreditPurchaseJob)

            expect(result.wallet_transaction).to have_attributes(
              invoice_requires_successful_payment: true,
              request_digest: digest_of(
                credit_amount_cents: 10_000, purchase_amount_cents: 5_000, invoice_requires_successful_payment: true
              )
            )
          end
        end
      end

      it "builds a credit purchase invoice of the customer" do
        invoice = result.wallet_transaction.invoice

        expect(invoice).to have_attributes(invoice_type: "credit_purchase", customer_id: customer.id, currency: "USD")
        expect(invoice.fees.sole.amount_cents).to eq(5_000)
      end

      it "does not move the balance" do
        expect { result }.not_to change { contract_wallet.reload.balance_cents }
        expect(CatalogWallets::RefreshJob).not_to have_been_enqueued
      end

      context "when the invoice can't be built" do
        let(:refused) { BaseService::Result.new.forbidden_failure!(code: "wallet_transaction_not_pending") }

        before { allow(Invoices::CreateCreditPurchaseService).to receive(:call).and_return(refused) }

        it_behaves_like "a refused top-up"

        it "returns the builder's error" do
          expect(result.error).to be_a(BaseService::ForbiddenFailure)
          expect(result.error.code).to eq("wallet_transaction_not_pending")
        end

        context "when the caller holds a transaction" do
          subject(:result) { ApplicationRecord.transaction { described_class.call(contract_wallet:, params:) } }

          it_behaves_like "a refused top-up"
        end
      end
    end

    context "when the entry is invalid" do
      let(:invalid_entry) { CatalogWalletTransaction.new.tap(&:validate) }

      before { allow(CatalogWallets::Ledger::SettleService).to receive(:call!).and_raise(ActiveRecord::RecordInvalid.new(invalid_entry)) }

      it_behaves_like "a refused top-up"

      it "returns a validation failure" do
        expect(result.error).to be_a(BaseService::ValidationFailure)
      end
    end

    context "without a credit amount" do
      let(:params) { {external_id:} }

      it_behaves_like "an invalid top-up", :credit_amount, "value_is_mandatory"
    end

    context "with a null credit amount" do
      let(:params) { {credit_amount: nil, external_id:} }

      it_behaves_like "an invalid top-up", :credit_amount, "value_is_mandatory"
    end

    context "with a credit amount finer than the currency" do
      let(:params) { {credit_amount: "100.501", external_id:} }

      it_behaves_like "an invalid top-up", :credit_amount, "value_is_invalid"
    end

    context "with a numeric credit amount" do
      let(:params) { {credit_amount: 100, external_id:} }

      it_behaves_like "an invalid top-up", :credit_amount, "value_is_invalid"
    end

    context "with an invalid credit amount" do
      context "with an invalid purchase amount" do
        let(:params) { {credit_amount: "abc", purchase_amount_cents: -1, external_id:} }

        it_behaves_like "an invalid top-up", :credit_amount, "value_is_invalid"
      end
    end

    [-1, 1.5, "5000", nil, true, CatalogWallets::ParseAmountService::BIGINT_MAX + 1].each do |purchase_amount_cents|
      context "with a purchase amount of #{purchase_amount_cents.inspect}" do
        let(:params) { {credit_amount: "100.00", purchase_amount_cents:, external_id:} }

        it_behaves_like "an invalid top-up", :purchase_amount_cents, "value_is_invalid"
      end
    end

    context "with the largest purchase amount" do
      let(:params) { {credit_amount: "100.00", purchase_amount_cents: CatalogWallets::ParseAmountService::BIGINT_MAX, external_id:} }

      it_behaves_like "an accepted top-up"
    end

    [0, 51, "1"].each do |priority|
      context "with a priority of #{priority.inspect}" do
        let(:params) { {credit_amount: "100.00", priority:, external_id:} }

        it_behaves_like "an invalid top-up", :priority, "value_is_invalid", {min: 1, max: CatalogWalletSettings::LOWEST_PRIORITY}
      end
    end

    context "with a priority of 50" do
      let(:params) { {credit_amount: "100.00", priority: 50, external_id:} }

      it_behaves_like "an accepted top-up"
    end

    context "with an invalid priority" do
      context "with an invalid ignore_top_up_limits" do
        let(:params) { {credit_amount: "100.00", priority: 0, ignore_top_up_limits: "yes", external_id:} }

        it_behaves_like "an invalid top-up", :priority, "value_is_invalid", {min: 1, max: CatalogWalletSettings::LOWEST_PRIORITY}
      end
    end

    context "with an ignore_top_up_limits that is not a boolean" do
      let(:params) { {credit_amount: "100.00", ignore_top_up_limits: "yes", external_id:} }

      it_behaves_like "an invalid top-up", :ignore_top_up_limits, "value_is_invalid"
    end

    ["no", 1, [true], {"value" => true}].each do |invoice_requires_successful_payment|
      context "with an invoice_requires_successful_payment of #{invoice_requires_successful_payment.inspect}" do
        let(:params) { {credit_amount: "100.00", invoice_requires_successful_payment:, external_id:} }

        it_behaves_like "an invalid top-up", :invoice_requires_successful_payment, "value_is_invalid"

        context "with a paid top-up" do
          let(:params) { super().merge(purchase_amount_cents: 5_000) }

          it_behaves_like "an invalid top-up", :invoice_requires_successful_payment, "value_is_invalid"
        end
      end
    end

    context "with a null ignore_top_up_limits" do
      let(:top_up_min_amount_cents) { 1_000 }
      let(:params) { {credit_amount: "100.00", ignore_top_up_limits: nil, external_id:} }

      it_behaves_like "an invalid top-up", :purchase_amount_cents, "amount_below_minimum", {min: 1_000}
    end

    context "with a top-up minimum" do
      let(:top_up_min_amount_cents) { 1_000 }

      context "with a purchase below it" do
        let(:params) { {credit_amount: "100.00", purchase_amount_cents: 999, external_id:} }

        it_behaves_like "an invalid top-up", :purchase_amount_cents, "amount_below_minimum", {min: 1_000}
      end

      context "with a free top-up" do
        let(:params) { {credit_amount: "100.00", external_id:} }

        it_behaves_like "an invalid top-up", :purchase_amount_cents, "amount_below_minimum", {min: 1_000}
      end

      context "with a purchase at it" do
        let(:params) { {credit_amount: "100.00", purchase_amount_cents: 1_000, external_id:} }

        it_behaves_like "an accepted top-up"
      end

      context "with no maximum" do
        let(:params) { {credit_amount: "100.00", purchase_amount_cents: 10_000_000, external_id:} }

        it_behaves_like "an accepted top-up"
      end

      context "with ignore_top_up_limits false" do
        let(:params) { {credit_amount: "100.00", purchase_amount_cents: 999, ignore_top_up_limits: false, external_id:} }

        it_behaves_like "an invalid top-up", :purchase_amount_cents, "amount_below_minimum", {min: 1_000}
      end

      context "with ignore_top_up_limits true" do
        let(:params) { {credit_amount: "100.00", ignore_top_up_limits: true, external_id:} }

        it_behaves_like "an accepted top-up"

        it "settles the free entry" do
          expect(result.wallet_transaction.status).to eq("settled")
        end
      end

      context "with ignore_top_up_limits as the string \"false\"" do
        let(:params) { {credit_amount: "100.00", ignore_top_up_limits: "false", external_id:} }

        it_behaves_like "an invalid top-up", :purchase_amount_cents, "amount_below_minimum", {min: 1_000}
      end

      context "with ignore_top_up_limits as the string \"true\"" do
        let(:params) { {credit_amount: "100.00", ignore_top_up_limits: "true", external_id:} }

        it_behaves_like "an accepted top-up"

        it "stores the digest of a boolean" do
          expect(result.wallet_transaction.request_digest).to eq(digest_of(credit_amount_cents: 10_000, ignore_top_up_limits: true))
        end
      end
    end

    context "with a top-up maximum" do
      let(:top_up_max_amount_cents) { 8_000 }

      context "with a purchase above it" do
        let(:params) { {credit_amount: "100.00", purchase_amount_cents: 8_001, external_id:} }

        it_behaves_like "an invalid top-up", :purchase_amount_cents, "amount_above_maximum", {max: 8_000}
      end

      context "with a purchase at it" do
        let(:params) { {credit_amount: "100.00", purchase_amount_cents: 8_000, external_id:} }

        it_behaves_like "an accepted top-up"
      end

      context "with no minimum" do
        let(:params) { {credit_amount: "100.00", external_id:} }

        it_behaves_like "an accepted top-up"
      end

      context "with ignore_top_up_limits true" do
        let(:params) { {credit_amount: "100.00", purchase_amount_cents: 8_001, ignore_top_up_limits: true, external_id:} }

        it_behaves_like "an accepted top-up"
      end
    end

    %i[draft pending terminated canceled].each do |status|
      context "when the contract is #{status}" do
        let(:contract) { create(:contract, status, organization:, customer:) }

        it_behaves_like "a refused top-up"

        it "refuses it" do
          expect(result.error).to be_a(BaseService::ForbiddenFailure)
          expect(result.error.code).to eq("contract_not_active")
        end
      end
    end

    context "when the contract has passed its end date" do
      let(:contract) { create(:contract, organization:, customer:, ended_at: 1.minute.ago) }

      it_behaves_like "a refused top-up"

      it "refuses it" do
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("contract_not_active")
      end
    end

    context "when the contract ends later" do
      let(:contract) { create(:contract, organization:, customer:, ended_at: 1.day.from_now) }

      it_behaves_like "an accepted top-up"
    end

    context "when the contract has ended since the wallet was loaded" do
      before { Contract.find(contract.id).update!(status: :terminated, terminated_at: Time.current) }

      it_behaves_like "a refused top-up"

      it "refuses it" do
        expect(result.error.code).to eq("contract_not_active")
      end
    end

    context "when the contract is terminated with an invalid purchase amount" do
      let(:contract) { create(:contract, :terminated, organization:, customer:) }
      let(:params) { {credit_amount: "100.00", purchase_amount_cents: -1, external_id:} }

      it_behaves_like "an invalid top-up", :purchase_amount_cents, "value_is_invalid"
    end

    context "when another request has deleted the wallet" do
      subject(:result) { described_class.call(contract_wallet: stale_contract_wallet, params:) }

      let(:stale_contract_wallet) { CatalogWallet.find(contract_wallet.id) }

      before do
        stale_contract_wallet
        contract_wallet.discard!
      end

      it_behaves_like "a refused top-up"

      it "returns a contract wallet not found failure" do
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("contract_wallet")
      end
    end

    context "when the customer's wallets are locked" do
      before { allow(Customers::LockService).to receive(:call).and_raise(BaseLockService::FailedToAcquireLock) }

      it_behaves_like "a refused top-up"

      it "returns a concurrency failure" do
        expect(result.error).to be_a(BaseService::LockAcquisitionFailure)
      end
    end

    context "without an external id" do
      let(:params) { {credit_amount: "100.50"} }

      it_behaves_like "an invalid top-up", :external_id, "value_is_mandatory"

      context "with an invalid credit amount" do
        let(:params) { {credit_amount: "abc"} }

        it_behaves_like "an invalid top-up", :external_id, "value_is_mandatory"
      end
    end

    [nil, "", "   "].each do |id|
      context "with an external id of #{id.inspect}" do
        let(:external_id) { id }

        it_behaves_like "an invalid top-up", :external_id, "value_is_mandatory"
      end
    end

    {
      "256 characters" => "a" * 256,
      "256 non-ASCII characters" => "\u00e9" * 256
    }.each do |label, id|
      context "with an external id of #{label}" do
        let(:external_id) { id }

        it_behaves_like "an invalid top-up", :external_id, "value_is_too_long", {max_length: 255}
      end
    end

    {
      "an Integer" => 1_234_567_890_123_456,
      "false" => false,
      "a list" => ["top-up-1"],
      "an object" => {"id" => "top-up-1"}
    }.each do |label, id|
      context "with an external id of #{label}" do
        let(:external_id) { id }

        it_behaves_like "an invalid top-up", :external_id, "value_is_invalid"
      end
    end

    {
      "1 character" => "a",
      "255 characters" => "a" * 255,
      "255 non-ASCII characters" => "\u00e9" * 255,
      "a non-ASCII character" => "top-up-\u00e9",
      "a control character" => "top-up-1\n",
      "spaces and symbols" => " !~ top-up id ~! "
    }.each do |label, id|
      context "with an external id of #{label}" do
        let(:external_id) { id }

        it_behaves_like "an accepted top-up"
      end
    end

    context "when the same free top-up is sent twice" do
      it "returns the first entry" do
        first = described_class.call(contract_wallet:, params:)

        expect { result }
          .to not_change(CatalogWalletTransaction, :count)
          .and not_change { contract_wallet.reload.balance_cents }

        expect(result).to be_success
        expect(result.wallet_transaction.id).to eq(first.wallet_transaction.id)
        expect(result.replayed).to be(true)
        expect(contract_wallet.transactions.count).to eq(1)
        expect(contract_wallet.reload.balance_cents).to eq(10_050)
      end

      context "with the credit amount written another way" do
        it "returns the first entry" do
          first = described_class.call(contract_wallet:, params: {credit_amount: "100.5", external_id:})

          expect(result.wallet_transaction.id).to eq(first.wallet_transaction.id)
          expect(result.replayed).to be(true)
          expect(contract_wallet.transactions.count).to eq(1)
        end
      end
    end

    context "when the same paid top-up is sent twice" do
      let(:params) { {credit_amount: "100.00", purchase_amount_cents: 5_000, external_id:} }

      it "builds one invoice" do
        first = nil

        expect do
          first = described_class.call(contract_wallet:, params:)
          result
        end
          .to change(CatalogWalletTransaction, :count).by(1)
          .and change(Invoice.where(invoice_type: :credit_purchase), :count).by(1)
          .and change(Fee, :count).by(1)

        expect(result.wallet_transaction.id).to eq(first.wallet_transaction.id)
        expect(result.wallet_transaction.invoice_id).to eq(first.wallet_transaction.invoice_id)
        expect(result.replayed).to be(true)
      end
    end

    context "with an earlier top-up under the external id" do
      let(:earlier_entry) do
        create(
          :catalog_wallet_transaction,
          *earlier_traits,
          organization:,
          catalog_wallet: contract_wallet,
          credit_amount_cents: 10_050,
          external_id:,
          request_digest: digest_of(credit_amount_cents: 10_050)
        )
      end
      let(:earlier_traits) { [] }

      before { earlier_entry }

      shared_examples "a replayed top-up" do
        it "returns the earlier entry" do
          expect { result }
            .to not_change(CatalogWalletTransaction, :count)
            .and not_change(Invoice, :count)
            .and not_change(Fee, :count)
            .and not_change { contract_wallet.reload.balance_cents }

          expect(result).to be_success
          expect(result.wallet_transaction).to eq(earlier_entry)
          expect(result.replayed).to be(true)
        end

        it "does not enqueue a wallet refresh" do
          result

          expect(CatalogWallets::RefreshJob).not_to have_been_enqueued
        end
      end

      it_behaves_like "a replayed top-up"

      context "with the defaults sent explicitly" do
        let(:params) do
          {credit_amount: "100.5", purchase_amount_cents: 0, priority: 50, ignore_top_up_limits: false, metadata: nil, external_id:}
        end

        it_behaves_like "a replayed top-up"
      end

      context "when the contract has been terminated since" do
        let(:contract) { create(:contract, :terminated, organization:, customer:) }

        it_behaves_like "a replayed top-up"
      end

      context "when the wallet's limits have changed since" do
        let(:top_up_min_amount_cents) { 1_000 }

        it_behaves_like "a replayed top-up"
      end

      context "when the earlier entry has failed" do
        let(:earlier_traits) { [:failed] }

        it_behaves_like "a replayed top-up"

        it "returns it as failed" do
          expect(result.wallet_transaction.status).to eq("failed")
        end
      end

      context "with an invoice_requires_successful_payment" do
        let(:params) { {credit_amount: "100.50", invoice_requires_successful_payment: true, external_id:} }

        it_behaves_like "a replayed top-up"

        context "with a value that is not a boolean" do
          let(:params) { super().merge(invoice_requires_successful_payment: "no") }

          it_behaves_like "an invalid top-up", :invoice_requires_successful_payment, "value_is_invalid"
        end
      end

      context "with a paid top-up" do
        let(:paid_params) { {credit_amount: "100.50", purchase_amount_cents: 5_000, external_id:} }
        let(:params) { paid_params.merge(setting) }
        let(:earlier_entry) do
          described_class.call(
            contract_wallet:, params: {**paid_params, invoice_requires_successful_payment: earlier_value}
          ).wallet_transaction
        end

        [
          [false, {}, :replayed],
          [false, {invoice_requires_successful_payment: nil}, :replayed],
          [false, {invoice_requires_successful_payment: false}, :replayed],
          [false, {invoice_requires_successful_payment: "false"}, :replayed],
          [false, {invoice_requires_successful_payment: true}, :refused],
          [true, {invoice_requires_successful_payment: true}, :replayed],
          [true, {invoice_requires_successful_payment: "true"}, :replayed],
          [true, {}, :refused],
          [true, {invoice_requires_successful_payment: nil}, :refused],
          [true, {invoice_requires_successful_payment: false}, :refused]
        ].each do |earlier_value, setting, outcome|
          context "when it is sent with #{earlier_value}, then again with #{setting}" do
            let(:earlier_value) { earlier_value }
            let(:setting) { setting }

            if outcome == :replayed
              it_behaves_like "a replayed top-up"
            else
              it_behaves_like "an invalid top-up", :external_id, "value_already_exists"
            end
          end
        end

        context "when the earlier one was stored before the endpoint read the field" do
          let(:setting) { {} }
          let(:earlier_entry) do
            create(
              :catalog_wallet_transaction,
              :pending,
              organization:,
              catalog_wallet: contract_wallet,
              credit_amount_cents: 10_050,
              purchase_amount_cents: 5_000,
              invoice_requires_successful_payment: true,
              external_id:,
              request_digest: digest_of(credit_amount_cents: 10_050, purchase_amount_cents: 5_000)
            )
          end

          it_behaves_like "a replayed top-up"

          it "keeps requiring the payment" do
            expect(result.wallet_transaction.invoice_requires_successful_payment).to be(true)
          end
        end
      end

      context "with metadata on both requests" do
        let(:earlier_entry) do
          create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, credit_amount_cents: 10_050, external_id:,
            request_digest: digest_of(credit_amount_cents: 10_050, metadata: {"cost_center" => "rnd", "po_number" => "PO-42"}))
        end

        context "with the same metadata in another key order" do
          let(:params) { {credit_amount: "100.50", external_id:, metadata: {"po_number" => "PO-42", "cost_center" => "rnd"}} }

          it_behaves_like "a replayed top-up"

          it "writes no metadata" do
            expect { result }.not_to change(Metadata::ItemMetadata, :count)
            expect(earlier_entry.reload.metadata).to be_nil
          end
        end

        context "with other metadata" do
          let(:params) { {credit_amount: "100.50", external_id:, metadata: {"po_number" => "PO-43", "cost_center" => "rnd"}} }

          it_behaves_like "an invalid top-up", :external_id, "value_already_exists"
        end

        context "without metadata" do
          it_behaves_like "an invalid top-up", :external_id, "value_already_exists"
        end
      end

      {
        "metadata" => {credit_amount: "100.50", metadata: {"po_number" => "PO-42"}},
        "an empty metadata" => {credit_amount: "100.50", metadata: {}},
        "another credit amount" => {credit_amount: "100.51"},
        "another purchase amount" => {credit_amount: "100.50", purchase_amount_cents: 1},
        "another priority" => {credit_amount: "100.50", priority: 49},
        "ignore_top_up_limits true" => {credit_amount: "100.50", ignore_top_up_limits: true}
      }.each do |label, request|
        context "with #{label}" do
          let(:params) { request.merge(external_id:) }

          it_behaves_like "an invalid top-up", :external_id, "value_already_exists"
        end
      end
    end

    context "with an outbound entry under the external id" do
      before do
        create(
          :catalog_wallet_transaction,
          organization:,
          catalog_wallet: contract_wallet,
          direction: "outbound",
          reason: "void",
          purchase_amount_cents: nil,
          credit_amount_cents: 10_050,
          remaining_credit_amount_cents: nil,
          external_id:,
          request_digest: digest_of(credit_amount_cents: 10_050)
        )
      end

      it_behaves_like "an invalid top-up", :external_id, "value_already_exists"
    end

    context "with an inbound entry of another reason under the external id" do
      before do
        create(
          :catalog_wallet_transaction,
          organization:,
          catalog_wallet: contract_wallet,
          reason: "invoice_void",
          credit_amount_cents: 10_050,
          external_id:,
          request_digest: digest_of(credit_amount_cents: 10_050)
        )
      end

      it_behaves_like "an invalid top-up", :external_id, "value_already_exists"
    end

    context "with an entry of another wallet under the external id" do
      let(:other_entry) do
        create(
          :catalog_wallet_transaction,
          organization:,
          catalog_wallet: other_wallet,
          credit_amount_cents: 10_050,
          external_id:,
          request_digest: digest_of(credit_amount_cents: 10_050)
        )
      end

      before { other_entry }

      it "writes a new entry" do
        expect { result }
          .to change(CatalogWalletTransaction, :count).by(1)
          .and change { contract_wallet.reload.balance_cents }.by(10_050)

        expect(result.wallet_transaction).not_to eq(other_entry)
        expect(result.replayed).to be(false)
      end
    end

    context "when a concurrent request wrote the external id after the lookup" do
      before do
        create(
          :catalog_wallet_transaction,
          organization:,
          catalog_wallet: contract_wallet,
          credit_amount_cents: 10_050,
          external_id:,
          request_digest: digest_of(credit_amount_cents: 10_050)
        )

        allow(contract_wallet).to receive(:transactions).and_wrap_original do |original|
          original.call.tap { |transactions| allow(transactions).to receive(:find_by).and_return(nil) }
        end
      end

      it_behaves_like "an invalid top-up", :external_id, "value_already_exists"
    end

    context "when the write breaks another unique index" do
      let(:params) { {credit_amount: "100.00", purchase_amount_cents: 5_000, external_id:} }

      before do
        allow(Invoices::CreateCreditPurchaseService).to receive(:call!).and_raise(ActiveRecord::RecordNotUnique)
      end

      it "raises the violation" do
        expect { result }.to raise_error(ActiveRecord::RecordNotUnique)
      end
    end
  end

  context "when the wallet is deleted at the same time", transaction: false do
    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:, currency: "USD") }
    let(:params) { {credit_amount: "100.00", purchase_amount_cents: 5_000, external_id:} }
    let(:locked) { Queue.new }
    let(:release) { Queue.new }

    # Frees a call left waiting by a failed expectation.
    after { release << true }

    def top_up(wallet_id)
      top_up_params = params
      race { described_class.call(contract_wallet: CatalogWallet.find(wallet_id), params: top_up_params) }
    end

    def destroy(wallet_id)
      race { ContractWallets::DestroyService.call(contract_wallet: CatalogWallet.find(wallet_id)) }
    end

    context "when the top-up holds its locks first" do
      before do
        paused = false
        # Pauses once, before the entry is written, so only the top-up's own locks can make the destroy wait.
        allow(Customers::LockService).to receive(:call).and_wrap_original do |original, **kwargs, &block|
          original.call(**kwargs) do
            unless paused
              paused = true
              locked << true
              release.pop
            end
            block.call
          end
        end
      end

      it "makes the destroy wait and keeps the wallet" do
        wallet_id = contract_wallet.id

        Timeout.timeout(20) do
          top_up_thread = top_up(wallet_id)
          locked.pop

          destroyer = destroy(wallet_id)
          sleep(0.01) until lock_waits.positive?

          release << true
          expect(top_up_thread.value).to be_success
          expect(destroyer.value.error.code).to eq("wallet_holds_credit")
        end

        wallet = CatalogWallet.with_discarded.find(wallet_id)
        expect(wallet).not_to be_discarded
        expect(wallet.transactions.count).to eq(1)
      end
    end

    context "when the destroy holds its locks first" do
      before do
        # Pauses the destroy inside its transaction, right before it discards the wallet.
        allow(UsageMonitoring::CatalogWalletAlerts::DeleteAllService).to receive(:call!).and_wrap_original do |original, **kwargs|
          locked << true
          release.pop
          original.call(**kwargs)
        end
      end

      it "makes the top-up wait and answers not found" do
        wallet_id = contract_wallet.id

        Timeout.timeout(20) do
          destroyer = destroy(wallet_id)
          locked.pop

          top_up_thread = top_up(wallet_id)
          sleep(0.01) until lock_waits.positive?

          release << true
          expect(destroyer.value).to be_success
          expect(top_up_thread.value.error).to be_a(BaseService::NotFoundFailure)
        end

        expect(CatalogWalletTransaction.where(catalog_wallet_id: wallet_id).count).to eq(0)
      end
    end
  end

  context "when the same top-up is sent twice at the same time", transaction: false do
    subject(:outcomes) do
      wallet_id = contract_wallet.id
      top_up_params = params
      send_top_up = -> { race { described_class.call(contract_wallet: CatalogWallet.find(wallet_id), params: top_up_params) } }

      Timeout.timeout(20) do
        first = send_top_up.call
        locked.pop

        second = send_top_up.call
        sleep(0.01) until lock_waits.positive?

        release << true
        [first, second].map(&:value)
      end
    end

    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:, currency: "USD") }
    let(:locked) { Queue.new }
    let(:release) { Queue.new }

    before do
      paused = false
      # Read here: the threads can't evaluate a let while the subject is being memoized.
      locked_queue = locked
      release_queue = release
      # Pauses the first call once it holds every lock, so the second has to wait for its commit.
      allow(Customers::LockService).to receive(:call).and_wrap_original do |original, **kwargs, &block|
        original.call(**kwargs) do
          unless paused
            paused = true
            locked_queue << true
            release_queue.pop
          end
          block.call
        end
      end
    end

    # Frees a call left waiting by a failed expectation.
    after { release << true }

    it "writes one entry" do
      expect(outcomes.map(&:success?)).to eq([true, true])
      expect(outcomes.map(&:replayed)).to match_array([false, true])
      expect(outcomes.map { it.wallet_transaction.id }.uniq.size).to eq(1)
      expect(contract_wallet.transactions.count).to eq(1)
      expect(contract_wallet.reload.balance_cents).to eq(10_050)
    end
  end
end
