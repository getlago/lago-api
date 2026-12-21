# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::ThresholdTopUp::CreateService do
  subject(:result) { described_class.call(wallet:) }

  let(:organization) { create(:organization) }
  let(:customer_attributes) { {} }
  let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "EUR", **customer_attributes) }
  let(:contract_traits) { [] }
  let(:contract) { create(:contract, *contract_traits, organization:, customer:, started_at: 1.month.ago) }
  let(:ongoing_balance_cents) { 2_500 }
  let(:last_ongoing_balance_sync_at) { 10.minutes.ago }
  let(:wallet) do
    create(
      :catalog_wallet,
      organization:,
      customer:,
      contract:,
      balance_cents: 9_000,
      ongoing_balance_cents:,
      last_ongoing_balance_sync_at:
    )
  end
  let(:purchase_amount_cents) { 5_500 }
  let(:allocation_attributes) { {} }
  let(:credit_allocation) do
    create(
      :catalog_wallet_credit_allocation,
      :ongoing_balance,
      organization:,
      catalog_wallet: wallet,
      threshold_amount_cents: 3_000,
      credit_amount_cents: 7_000,
      purchase_amount_cents:,
      priority: 12,
      invoice_requires_successful_payment: false,
      **allocation_attributes
    )
  end

  before do
    travel_to(Time.zone.parse("2027-01-10 12:00:00"))
    credit_allocation
    allow(Sentry).to receive(:capture_message)
  end

  shared_examples "a skipped top-up" do
    it "creates no entry" do
      expect { result }.not_to change(CatalogWalletTransaction, :count)

      expect(result).to be_success
      expect(result.wallet_transaction).to be_nil
    end
  end

  it "creates a pending automatic entry from the credit allocation" do
    expect(result).to be_success
    expect(result.wallet_transaction).to have_attributes(
      catalog_wallet_id: wallet.id,
      organization_id: organization.id,
      direction: "inbound",
      status: "pending",
      settled_at: nil,
      reason: "credit_allocation",
      allocation_type: "ongoing_balance",
      credit_allocation_id: credit_allocation.id,
      credit_amount_cents: 7_000,
      purchase_amount_cents: 5_500,
      priority: 12,
      invoice_requires_successful_payment: false,
      remaining_credit_amount_cents: 0
    )
  end

  it "opens a credit purchase invoice for the entry, finalized in a job" do
    expect { result }
      .to change(Invoice, :count).by(1)
      .and have_enqueued_job_after_commit(Invoices::FinalizeCreditPurchaseJob).exactly(:once)

    expect(result.wallet_transaction.invoice).to have_attributes(
      invoice_type: "credit_purchase",
      status: "open",
      total_amount_cents: 5_500
    )
  end

  it "leaves the balance untouched" do
    expect { result }.not_to change { wallet.reload.balance_cents }.from(9_000)
  end

  context "with a credit allocation that waits for payment" do
    let(:allocation_attributes) { {invoice_requires_successful_payment: true} }
    let(:stripe_provider) { create(:stripe_provider, organization:) }
    let(:customer_attributes) { {payment_provider: "stripe", payment_provider_code: stripe_provider.code} }

    before do
      stripe_customer = create(:stripe_customer, customer:, payment_provider: stripe_provider)
      create(:payment_method, payment_provider_customer: stripe_customer)
    end

    it "creates a pending entry that copies the payment setting" do
      expect(result.wallet_transaction).to have_attributes(
        status: "pending",
        invoice_requires_successful_payment: true,
        remaining_credit_amount_cents: 0
      )
    end

    it "opens a credit purchase invoice for the entry" do
      expect(result.wallet_transaction.invoice).to have_attributes(
        invoice_type: "credit_purchase",
        status: "open",
        total_amount_cents: 5_500
      )
    end

    it "leaves the balance untouched" do
      expect { result }.not_to change { wallet.reload.balance_cents }.from(9_000)
    end
  end

  context "with a free credit allocation" do
    let(:purchase_amount_cents) { 0 }

    it "settles the entry at once" do
      expect(result).to be_success
      expect(result.wallet_transaction).to have_attributes(
        status: "settled",
        settled_at: Time.current,
        purchase_amount_cents: 0,
        invoice_requires_successful_payment: nil,
        remaining_credit_amount_cents: 7_000,
        invoice_id: nil
      )
    end

    it "opens no invoice" do
      expect { result }.not_to change(Invoice, :count)
    end

    it "raises the balance by the credit" do
      expect { result }.to change { wallet.reload.balance_cents }.from(9_000).to(16_000)
    end
  end

  context "with a burst of automatic paid top-ups" do
    let(:last_ongoing_balance_sync_at) { 1.minute.ago }
    let(:entry_attributes) { {} }
    let(:recent_top_ups) { 3 }

    before do
      allow(Rails.logger).to receive(:warn)
      create_list(
        :catalog_wallet_transaction,
        recent_top_ups,
        :ongoing_balance,
        organization:,
        catalog_wallet: wallet,
        credit_allocation:,
        created_at: 5.minutes.ago,
        settled_at: 5.minutes.ago,
        **entry_attributes
      )
    end

    it "reports the burst to Sentry" do
      expect(result).to be_success

      expect(Sentry).to have_received(:capture_message).with(
        "Automatic contract wallet top-up burst",
        level: :warning,
        extra: {wallet_id: wallet.id, organization_id: organization.id, top_ups: 3}
      )
      expect(Rails.logger).to have_received(:warn)
        .with("Automatic contract wallet top-up burst wallet_id=#{wallet.id} organization_id=#{organization.id} top_ups=3")
    end

    it "still creates the entry" do
      expect(result.wallet_transaction).to have_attributes(status: "pending", allocation_type: "ongoing_balance")
    end

    context "with two recent top-ups" do
      let(:recent_top_ups) { 2 }

      it "reports nothing" do
        expect(result.wallet_transaction).to be_present
        expect(Sentry).not_to have_received(:capture_message)
      end

      context "with a third top-up before the window" do
        before do
          create(
            :catalog_wallet_transaction,
            :ongoing_balance,
            organization:,
            catalog_wallet: wallet,
            credit_allocation:,
            created_at: 11.minutes.ago,
            settled_at: 11.minutes.ago
          )
        end

        it "reports nothing" do
          expect(result.wallet_transaction).to be_present
          expect(Sentry).not_to have_received(:capture_message)
        end
      end
    end

    context "with free automatic top-ups" do
      let(:entry_attributes) { {purchase_amount_cents: 0} }

      it "reports nothing" do
        expect(result.wallet_transaction).to be_present
        expect(Sentry).not_to have_received(:capture_message)
      end
    end

    context "with explicit paid top-ups" do
      let(:entry_attributes) { {reason: "top_up", allocation_type: nil, credit_allocation: nil} }

      it "reports nothing" do
        expect(result.wallet_transaction).to be_present
        expect(Sentry).not_to have_received(:capture_message)
      end
    end

    context "with a free credit allocation" do
      let(:purchase_amount_cents) { 0 }

      it "reports nothing" do
        expect(result.wallet_transaction).to have_attributes(status: "settled")
        expect(Sentry).not_to have_received(:capture_message)
      end

      context "with free automatic top-ups" do
        let(:entry_attributes) { {purchase_amount_cents: 0} }

        it "reports nothing" do
          expect(result.wallet_transaction).to have_attributes(status: "settled")
          expect(Sentry).not_to have_received(:capture_message)
        end
      end
    end
  end

  context "with a failed automatic paid top-up within the pause" do
    before do
      create(:catalog_wallet_transaction, :ongoing_balance, :failed, organization:, catalog_wallet: wallet, credit_allocation:, failed_at: 30.minutes.ago)
    end

    it_behaves_like "a skipped top-up"
  end

  context "with a terminated contract" do
    let(:contract_traits) { [:terminated] }

    it_behaves_like "a skipped top-up"
  end

  context "with a discarded credit allocation" do
    let(:allocation_attributes) { {deleted_at: Time.current} }

    it_behaves_like "a skipped top-up"
  end

  context "with an ongoing balance above the threshold" do
    let(:ongoing_balance_cents) { 3_001 }

    it_behaves_like "a skipped top-up"
  end

  context "with a wallet refreshed above the threshold after it was loaded" do
    before do
      CatalogWallet.find(wallet.id).update!(ongoing_balance_cents: 3_001, last_ongoing_balance_sync_at: Time.current)
    end

    it_behaves_like "a skipped top-up"
  end

  context "with a pending explicit top-up lifting the balance above the threshold" do
    before { create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, credit_amount_cents: 900) }

    it_behaves_like "a skipped top-up"
  end

  context "with a pending automatic top-up" do
    before do
      create(:catalog_wallet_transaction, :ongoing_balance, :pending, organization:, catalog_wallet: wallet, credit_allocation:)
    end

    it_behaves_like "a skipped top-up"

    context "with a check that still finds the wallet due" do
      before do
        allow(CatalogWallets::ThresholdTopUp::Eligibility).to receive(:new).and_wrap_original do |original, **kwargs|
          original.call(**kwargs).tap { allow(it).to receive(:due?).and_return(true) }
        end
      end

      it "keeps the one pending automatic entry" do
        expect(result).to be_success
        expect(result.wallet_transaction).to be_nil
        expect(wallet.transactions.pending.allocation_type_ongoing_balance.count).to eq(1)
      end
    end
  end

  context "with an inbound entry settled on another wallet of the contract" do
    let(:other_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
    let(:settled_at) { Time.current }

    before { create(:catalog_wallet_transaction, organization:, catalog_wallet: other_wallet, settled_at:) }

    it "raises a refresh pending error without creating an entry" do
      expect { result }
        .to raise_error(described_class::RefreshPendingError)
        .and not_change(CatalogWalletTransaction, :count)
    end

    context "with the settlement before the last sync" do
      let(:settled_at) { 20.minutes.ago }

      it "creates the entry" do
        expect { result }.to change(CatalogWalletTransaction, :count).by(1)
      end
    end

    context "with the settlement at the last sync" do
      let(:settled_at) { last_ongoing_balance_sync_at }

      it "creates the entry" do
        expect { result }.to change(CatalogWalletTransaction, :count).by(1)
      end
    end
  end

  context "with an inbound entry settled on this wallet since the last sync" do
    before { create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, credit_amount_cents: 100) }

    it "raises a refresh pending error" do
      expect { result }.to raise_error(described_class::RefreshPendingError)
    end
  end

  context "with an outbound entry settled since the last sync" do
    before do
      create(:catalog_wallet_transaction, :invoice_application, organization:, catalog_wallet: wallet, credit_amount_cents: 100)
    end

    it "creates the entry" do
      expect { result }.to change(CatalogWalletTransaction, :count).by(1)
    end
  end

  context "with an inbound entry settled since the last sync on a wallet of another contract" do
    let(:other_contract) { create(:contract, organization:, customer:, started_at: 1.month.ago) }
    let(:other_wallet) { create(:catalog_wallet, organization:, customer:, contract: other_contract) }

    before { create(:catalog_wallet_transaction, organization:, catalog_wallet: other_wallet) }

    it "creates the entry" do
      expect { result }.to change(CatalogWalletTransaction, :count).by(1)
    end
  end

  context "with a draft of the contract" do
    let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:) }
    let(:changed_at) { 1.minute.ago }
    let(:invoice_attributes) { {status: :draft, updated_at: changed_at} }
    let(:invoice) { create(:invoice, organization:, customer:, invoice_type: :contract, **invoice_attributes) }

    before { create(:billing_operation, organization:, contract_rate_card:, invoice:, processed_at: 1.hour.ago) }

    shared_examples "a top-up waiting for a refresh" do
      it "raises a refresh pending error without creating an entry" do
        expect { result }
          .to raise_error(described_class::RefreshPendingError)
          .and not_change(CatalogWalletTransaction, :count)
      end

      it "flags the contract, so a refresh comes before the retries end" do
        expect { result }
          .to raise_error(described_class::RefreshPendingError)
          .and change { contract.reload.awaiting_wallet_refresh }.from(false).to(true)
      end
    end

    context "with a total changed since the last sync" do
      it_behaves_like "a top-up waiting for a refresh"

      context "when the rate card was removed" do
        before { contract_rate_card.discard! }

        it_behaves_like "a top-up waiting for a refresh"
      end

      context "when the caller holds a transaction" do
        subject(:result) { ApplicationRecord.transaction { described_class.call(wallet:) } }

        it "raises a refresh pending error" do
          expect { result }.to raise_error(described_class::RefreshPendingError)
        end
      end
    end

    context "with a deletion since the last sync" do
      let(:invoice_attributes) { {status: :deleted, updated_at: changed_at} }

      it_behaves_like "a top-up waiting for a refresh"
    end

    context "with a finalization since the last sync" do
      let(:invoice_attributes) { {status: :finalized, finalized_at: changed_at} }

      it_behaves_like "a top-up waiting for a refresh"
    end

    context "with a finalization before the last sync" do
      let(:invoice_attributes) { {status: :finalized, finalized_at: 20.minutes.ago, updated_at: changed_at} }

      it "creates the entry, whatever wrote the invoice since" do
        expect { result }.to change(CatalogWalletTransaction, :count).by(1)
      end
    end

    context "with no change since the last sync" do
      let(:changed_at) { last_ongoing_balance_sync_at }

      it "creates the entry" do
        expect { result }.to change(CatalogWalletTransaction, :count).by(1)
      end
    end

    context "with a change on another contract since the last sync" do
      let(:contract_rate_card) { create(:contract_rate_card, organization:, contract: other_contract) }
      let(:other_contract) { create(:contract, organization:, customer:, started_at: 1.month.ago) }

      it "creates the entry" do
        expect { result }.to change(CatalogWalletTransaction, :count).by(1)
      end
    end
  end

  context "when usage events flagged the contract since the last sync" do
    let(:contract) do
      create(:contract, organization:, customer:, started_at: 1.month.ago, awaiting_wallet_refresh: true)
    end
    let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: :sum_agg, field_name: "units") }
    let(:rate_card) do
      create(:rate_card, organization:, product: create(:product, :metered, organization:, billable_metric:), currency: "EUR")
    end
    let(:event_units) { [65, 5] }

    before do
      effective_from = Time.zone.parse("2027-01-01")
      create(:rate_card_rate, organization:, rate_card:, effective_from:, rate_properties: {"amount" => "1"})
      create(:contract_rate_card, organization:, contract:, rate_card:,
        effective_date: effective_from.to_date, billing_anchor_date: effective_from.to_date)
      event_units.each do |units|
        create(:event, organization:, customer:, external_subscription_id: contract.external_id,
          code: billable_metric.code, timestamp: 1.minute.ago, properties: {"units" => units})
      end
    end

    shared_examples "a top-up waiting for a new price" do
      it "raises a refresh pending error without creating an entry" do
        expect { result }
          .to raise_error(described_class::RefreshPendingError)
          .and not_change(CatalogWalletTransaction, :count)
      end

      it "keeps the contract flagged" do
        expect { result }.to raise_error(described_class::RefreshPendingError)
        expect(contract.reload.awaiting_wallet_refresh).to be(true)
      end
    end

    it "prices the usage again, then creates the entry" do
      expect { result }.to change(CatalogWalletTransaction, :count).by(1)

      expect(wallet.reload).to have_attributes(
        balance_cents: 9_000, # the 7_000 of credit are still pending
        ongoing_balance_cents: 9_000 - 6_500 - 500, # balance before the top-up - 70 units at 1.00
        last_ongoing_balance_sync_at: Time.current
      )
    end

    context "with a correction that lifts the ongoing balance above the threshold" do
      let(:event_units) { [65, -65] }

      it_behaves_like "a skipped top-up"

      it "writes the new ongoing balance" do
        expect { result }.to change { wallet.reload.ongoing_balance_cents }.from(2_500).to(9_000)
        expect(contract.reload.awaiting_wallet_refresh).to be(false)
      end
    end

    context "when another event flags the contract during the pricing" do
      before do
        allow(CatalogWallets::OngoingBalance::RefreshService).to receive(:call).and_wrap_original do |original, **arguments|
          original.call(**arguments).tap { Contract.find(contract.id).update_awaiting_wallet_refresh!(true) }
        end
      end

      it "creates the entry, since events flag a busy contract after every refresh" do
        expect { result }.to change(CatalogWalletTransaction, :count).by(1)
        expect(CatalogWallets::OngoingBalance::RefreshService).to have_received(:call).once
      end
    end

    context "when a ledger move changes the wallet during the pricing" do
      before do
        allow(CatalogWallets::OngoingBalance::EstimateService).to receive(:call).and_wrap_original do |original, **arguments|
          original.call(**arguments).tap { CatalogWallet.find(wallet.id).update!(balance_cents: 8_000) }
        end
      end

      it_behaves_like "a top-up waiting for a new price"
    end

    context "when the provider cannot tax the usage" do
      before do
        allow(CatalogWallets::OngoingBalance::EstimateService).to receive(:call).and_return(
          CatalogWallets::OngoingBalance::EstimateService::Result.new
            .third_party_failure!(third_party: "anrok", error_code: "timeout", error_message: "timeout")
        )
      end

      it_behaves_like "a top-up waiting for a new price"
    end

    [
      BaseService::ThrottlingError.new(provider_name: "anrok"),
      ActiveRecord::LockWaitTimeout.new,
      Integrations::Aggregator::TimeoutError.new
    ].each do |error|
      context "when the pricing raises #{error.class}" do
        before { allow(CatalogWallets::OngoingBalance::EstimateService).to receive(:call).and_raise(error) }

        it_behaves_like "a top-up waiting for a new price"
      end
    end

    context "with an ongoing balance above the threshold" do
      let(:ongoing_balance_cents) { 3_001 }

      before { allow(CatalogWallets::OngoingBalance::RefreshService).to receive(:call).and_call_original }

      it_behaves_like "a skipped top-up"

      it "does not price the usage" do
        result

        expect(CatalogWallets::OngoingBalance::RefreshService).not_to have_received(:call)
      end
    end

    context "when the customer has a tax error" do
      before do
        create(:error_detail, owner: customer, organization:, error_code: :tax_error)
        allow(CatalogWallets::OngoingBalance::RefreshService).to receive(:call).and_call_original
      end

      it_behaves_like "a skipped top-up"

      it "does not price the usage" do
        result

        expect(CatalogWallets::OngoingBalance::RefreshService).not_to have_received(:call)
      end
    end
  end

  context "when it rechecks the wallet after a failed automatic top-up" do
    subject(:result) { described_class.call(wallet:, failed_transaction_id: failed_top_up.id) }

    let(:failed_top_up) { create_failed_top_up(failed_at: 65.minutes.ago) }

    before { failed_top_up }

    def create_failed_top_up(failed_at:, **attributes)
      create(:catalog_wallet_transaction, :ongoing_balance, :failed, organization:, catalog_wallet: wallet, credit_allocation:,
        purchase_amount_cents: 5_500, created_at: failed_at - 1.minute, failed_at:, **attributes)
    end

    it "creates the entry" do
      expect { result }.to change(CatalogWalletTransaction, :count).by(1)
    end

    context "with a later failed automatic top-up, itself past its pause" do
      before { create_failed_top_up(failed_at: 61.minutes.ago) }

      it_behaves_like "a skipped top-up"

      context "with a draft of the contract changed since the last sync" do
        let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:) }

        before do
          create(:billing_operation, organization:, contract_rate_card:, invoice: create(:invoice, :draft, organization:, customer:))
        end

        it_behaves_like "a skipped top-up"
      end

      context "when an event flagged the contract since the last sync" do
        let(:contract) do
          create(:contract, organization:, customer:, started_at: 1.month.ago, awaiting_wallet_refresh: true)
        end

        before { allow(CatalogWallets::OngoingBalance::RefreshService).to receive(:call).and_call_original }

        it "does not price the usage" do
          result

          expect(CatalogWallets::OngoingBalance::RefreshService).not_to have_received(:call)
        end
      end
    end

    context "with a later failed explicit top-up" do
      before { create_failed_top_up(failed_at: 61.minutes.ago, reason: "top_up", allocation_type: nil, credit_allocation: nil) }

      it "creates the entry" do
        expect { result }.to change(CatalogWalletTransaction, :count).by(1)
      end
    end

    context "with a later automatic top-up settled since" do
      before do
        create(:catalog_wallet_transaction, :ongoing_balance, organization:, catalog_wallet: wallet, credit_allocation:,
          purchase_amount_cents: 5_500, created_at: 30.minutes.ago, settled_at: 30.minutes.ago)
      end

      it "creates the entry" do
        expect { result }.to change(CatalogWalletTransaction, :count).by(1)
      end
    end
  end

  context "when the customer has a tax error" do
    before { create(:error_detail, owner: customer, organization:, error_code: :tax_error) }

    it_behaves_like "a skipped top-up"

    context "with an inbound entry settled on this wallet since the last sync" do
      before { create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, credit_amount_cents: 100) }

      it_behaves_like "a skipped top-up"
    end
  end

  context "when the customer lock is busy" do
    before { allow(Customers::LockService).to receive(:call).and_raise(BaseLockService::FailedToAcquireLock) }

    it "returns a lock acquisition failure" do
      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::LockAcquisitionFailure)
    end
  end

  context "when the purchase builder fails" do
    let(:builder_result) { Invoices::CreateCreditPurchaseService::Result.new.forbidden_failure!(code: "wallet_transaction_not_pending") }

    before { allow(Invoices::CreateCreditPurchaseService).to receive(:call).and_return(builder_result) }

    it "returns its failure without keeping the entry" do
      expect { result }.not_to change(CatalogWalletTransaction, :count)

      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("wallet_transaction_not_pending")
    end

    context "when the caller holds a transaction" do
      subject(:result) { ApplicationRecord.transaction { described_class.call(wallet:) } }

      it "returns its failure without keeping the entry" do
        expect { result }.not_to change(CatalogWalletTransaction, :count)

        expect(result).to be_failure
      end
    end
  end

  context "when another unique index refuses the write" do
    let(:database_result) { instance_double(PG::Result, error_field: "index_other") }
    let(:database_error) { PG::UniqueViolation.new("duplicate value") }

    before do
      allow(database_error).to receive(:result).and_return(database_result)
      allow(Invoices::CreateCreditPurchaseService).to receive(:call!) do
        raise ActiveRecord::RecordNotUnique.new("duplicate value"), cause: database_error
      end
    end

    it "raises the violation" do
      expect { result }.to raise_error(ActiveRecord::RecordNotUnique)
    end
  end

  context "with two top-ups at the same time", transaction: false do
    subject(:outcomes) do
      wallet_id = wallet.id
      barrier = Concurrent::CyclicBarrier.new(2)

      Array.new(2) do
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            racing_wallet = CatalogWallet.find(wallet_id)
            barrier.wait(5)
            described_class.call(wallet: racing_wallet)
          end
        rescue => e
          e
        end
      end.map(&:value)
    end

    it "tops the wallet up once" do
      outcomes

      expect(wallet.transactions.allocation_type_ongoing_balance.count).to eq(1)
      expect(wallet.reload.balance_cents).to eq(9_000) # the 7_000 of credit are still pending
    end
  end
end
