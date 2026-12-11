# frozen_string_literal: true

require "rails_helper"

describe ContractWallets::VoidEntryService do
  subject(:result) { described_class.call(contract_wallet:, wallet_transaction: entry, params:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:, currency: "USD") }
  let_it_be(:contract) { create(:contract, organization:, customer:) }

  let(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "USD", balance_cents: 10_000) }
  let(:entry) { create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, credit_amount_cents: 10_000) }
  let(:params) { {credit_amount: "30.25", external_id:} }
  let(:external_id) { "void-0123456789abcdef" }

  def digest_of(credit_amount_cents)
    Digest::SHA256.hexdigest({wallet_transaction_id: entry.id, credit_amount_cents:}.to_json)
  end

  before { entry }

  shared_examples "a refused void" do
    it "writes nothing" do
      expect { result }
        .to not_change(CatalogWalletTransaction, :count)
        .and not_change { contract_wallet.reload.balance_cents }
        .and not_change { entry.reload.remaining_credit_amount_cents }

      expect(result).to be_failure
    end
  end

  shared_examples "an invalid void" do |field, error_code|
    it_behaves_like "a refused void"

    it "names the field" do
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(result.error.messages).to eq({field => [error_code]})
    end
  end

  it "voids the amount from the entry through the ledger" do
    freeze_time do
      expect(result).to be_success
      expect(result.replayed).to be(false)
      expect(result.wallet_transaction).to have_attributes(
        direction: "outbound", status: "settled", reason: "void", settled_at: Time.current, invoice_id: nil,
        credit_amount_cents: 3_025, external_id:, request_digest: digest_of(3_025)
      )
      expect(result.wallet_transaction.fundings.map { [it.inbound_transaction_id, it.fee_id, it.credit_amount_cents] })
        .to eq([[entry.id, nil, 3_025]])
      expect(entry.reload).to have_attributes(status: "settled", remaining_credit_amount_cents: 10_000 - 3_025)
      expect(contract_wallet.reload.balance_cents).to eq(10_000 - 3_025)
    end
  end

  context "without an amount" do
    let(:params) { {external_id:} }

    it "voids what the entry has left, as v1" do
      expect(result.wallet_transaction).to have_attributes(credit_amount_cents: 10_000, request_digest: digest_of(nil))
      expect(entry.reload.remaining_credit_amount_cents).to eq(0)
      expect(contract_wallet.reload.balance_cents).to eq(0)
    end

    context "when the entry was spent since it was loaded" do
      subject(:result) { described_class.call(contract_wallet:, wallet_transaction: loaded_entry, params:) }

      let(:loaded_entry) { CatalogWalletTransaction.find(entry.id) }

      before do
        loaded_entry
        entry.update!(remaining_credit_amount_cents: 7_000)
      end

      it "voids what it has left when the wallet is locked" do
        expect(result.wallet_transaction.credit_amount_cents).to eq(7_000)
        expect(entry.reload.remaining_credit_amount_cents).to eq(0)
      end
    end

    context "when the entry has nothing left" do
      before { entry.update!(remaining_credit_amount_cents: 0) }

      it_behaves_like "a refused void"

      it "answers that nothing remains" do
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("wallet_transaction_empty")
      end
    end
  end

  context "with the whole remaining amount" do
    let(:params) { {credit_amount: "100", external_id:} }

    it "voids it" do
      expect(result.wallet_transaction.credit_amount_cents).to eq(10_000)
      expect(entry.reload.remaining_credit_amount_cents).to eq(0)
    end
  end

  context "with an amount on an entry that has nothing left" do
    before { entry.update!(remaining_credit_amount_cents: 0) }

    it_behaves_like "an invalid void", :credit_amount, "exceeds_remaining_credit"
  end

  context "with more than the entry has left" do
    let(:params) { {credit_amount: "100.01", external_id:} }

    it_behaves_like "an invalid void", :credit_amount, "exceeds_remaining_credit"
  end

  context "with an invalid amount" do
    let(:params) { {credit_amount: "0", external_id:} }

    it_behaves_like "an invalid void", :credit_amount, "value_is_invalid"
  end

  context "without an external id" do
    let(:params) { {credit_amount: "30.25"} }

    it_behaves_like "an invalid void", :external_id, "value_is_mandatory"
  end

  context "with an external id that is not a string" do
    let(:external_id) { 42 }

    it_behaves_like "an invalid void", :external_id, "value_is_invalid"
  end

  {
    "pending" => {status: :pending, settled_at: nil, remaining_credit_amount_cents: 0},
    "failed" => {status: :failed, settled_at: nil, failed_at: Time.current, remaining_credit_amount_cents: 0},
    "outbound" => {direction: :outbound, reason: :void, purchase_amount_cents: nil, remaining_credit_amount_cents: nil}
  }.each do |label, attributes|
    context "with a #{label} entry" do
      let(:entry) do
        create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, credit_amount_cents: 10_000, **attributes)
      end

      it_behaves_like "a refused void"

      it "answers that the entry can't be spent" do
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("wallet_transaction_not_spendable")
      end

      context "without an amount" do
        let(:params) { {external_id:} }

        it "answers that the entry can't be spent, not that it is empty" do
          expect(result.error.code).to eq("wallet_transaction_not_spendable")
        end
      end
    end
  end

  context "with a terminated contract whose wallet is still live" do
    let(:contract_wallet) do
      create(:catalog_wallet, organization:, customer:, contract: create(:contract, :terminated, organization:, customer:),
        currency: "USD", balance_cents: 10_000)
    end

    it "voids it, as a wallet stays live until it is terminated" do
      expect(result).to be_success
      expect(entry.reload.remaining_credit_amount_cents).to eq(10_000 - 3_025)
    end
  end

  context "with a wallet deleted since it was loaded" do
    before { CatalogWallet.find(contract_wallet.id).discard! }

    it_behaves_like "a refused void"

    it "answers that the wallet is not found" do
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.resource).to eq("contract_wallet")
    end
  end

  context "with a terminated wallet" do
    before { contract_wallet.update!(terminated_at: Time.current) }

    it_behaves_like "a refused void"

    it "answers that the wallet is terminated, as v1" do
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("wallet_terminated")
    end
  end

  context "when the request is retried" do
    before { described_class.call(contract_wallet:, wallet_transaction: entry, params:) }

    it "returns the first void and voids nothing more" do
      expect { result }.not_to change(CatalogWalletTransaction, :count)
      expect(result.replayed).to be(true)
      expect(result.wallet_transaction.credit_amount_cents).to eq(3_025)
      expect(entry.reload.remaining_credit_amount_cents).to eq(10_000 - 3_025)
    end

    context "with a whole void, once the entry is empty" do
      let(:params) { {external_id:} }

      it "returns the first void" do
        expect(result.replayed).to be(true)
        expect(result.wallet_transaction.credit_amount_cents).to eq(10_000)
      end
    end

    context "when the wallet was terminated since" do
      before { contract_wallet.update!(terminated_at: Time.current) }

      it "returns the first void" do
        expect(result.replayed).to be(true)
        expect(result.wallet_transaction.credit_amount_cents).to eq(3_025)
      end
    end

    context "with the same amount written with more decimals" do
      subject(:result) { described_class.call(contract_wallet:, wallet_transaction: entry, params: {credit_amount: "30.250", external_id:}) }

      it "returns the first void" do
        expect { result }.not_to change(CatalogWalletTransaction, :count)
        expect(result.replayed).to be(true)
        expect(result.wallet_transaction.credit_amount_cents).to eq(3_025)
      end
    end

    context "with another amount under the same external id" do
      subject(:result) { described_class.call(contract_wallet:, wallet_transaction: entry, params: {credit_amount: "1", external_id:}) }

      it_behaves_like "an invalid void", :external_id, "value_already_exists"
    end

    context "with the amount a whole void came to" do
      subject(:result) { described_class.call(contract_wallet:, wallet_transaction: entry, params: {credit_amount: "100", external_id:}) }

      let(:params) { {external_id:} }

      it_behaves_like "an invalid void", :external_id, "value_already_exists"
    end
  end

  context "with an external id already used to void an entry of another wallet of the contract" do
    let(:other_wallet) { create(:catalog_wallet, organization:, customer:, contract:, currency: "USD", balance_cents: 5_000) }

    before do
      other_entry = create(:catalog_wallet_transaction, organization:, catalog_wallet: other_wallet, credit_amount_cents: 5_000)
      described_class.call!(contract_wallet: other_wallet, wallet_transaction: other_entry, params:)
    end

    it "voids it as a new request, since an external id is unique per wallet" do
      expect { result }.to change(contract_wallet.transactions.outbound, :count).by(1)
      expect(result.replayed).to be(false)
      expect(result.wallet_transaction).to have_attributes(catalog_wallet_id: contract_wallet.id, credit_amount_cents: 3_025)
      expect(entry.reload.remaining_credit_amount_cents).to eq(10_000 - 3_025)
    end
  end

  context "with an external id already used to void another entry" do
    before do
      other_entry = create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, credit_amount_cents: 5_000)
      described_class.call(contract_wallet:, wallet_transaction: other_entry, params:)
    end

    it_behaves_like "an invalid void", :external_id, "value_already_exists"
  end

  context "when a concurrent request wrote the external id after the lookup" do
    before do
      create(:catalog_wallet_transaction, organization:, catalog_wallet: contract_wallet, external_id:)

      allow(contract_wallet).to receive(:transactions).and_wrap_original do |original|
        original.call.tap { |transactions| allow(transactions).to receive(:find_by).and_return(nil) }
      end
    end

    it_behaves_like "an invalid void", :external_id, "value_already_exists"
  end

  context "when the write breaks another unique index" do
    before { allow(CatalogWallets::Ledger::DebitService).to receive(:call!).and_raise(ActiveRecord::RecordNotUnique) }

    it "raises the violation" do
      expect { result }.to raise_error(ActiveRecord::RecordNotUnique)
    end
  end

  context "with an external id already used by a top-up" do
    before { entry.update!(external_id:) }

    it_behaves_like "an invalid void", :external_id, "value_already_exists"
  end

  context "when the wallet's lock is held" do
    before do
      allow(Customers::LockService).to receive(:call).and_raise(BaseLockService::FailedToAcquireLock, "Failed to acquire lock")
    end

    it_behaves_like "a refused void"

    it "answers a lock acquisition error" do
      expect(result.error.code).to eq("lock_acquisition_failed")
    end
  end
end
