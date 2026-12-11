# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::OngoingBalance::RefreshService do
  subject(:result) { described_class.call(contract:, timestamp:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "EUR") }
  let(:contract) { create(:contract, organization:, customer:, awaiting_wallet_refresh: true, started_at: Time.zone.parse("2027-01-01")) }
  let(:timestamp) { Time.zone.parse("2027-02-10 12:00:00") }
  let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: :count_agg) }
  let(:support_card) { create_card(create(:product, :fixed, organization:), "50", units: 1) }
  let(:wallet) { create_wallet(24_000) }
  let(:empty_wallet) { create_wallet(0) }

  before do
    freeze_time
    support_card
    create_card(create(:product, :metered, organization:, billable_metric:), "150")
    create_card(create(:product, :fixed, organization:), "100", units: 1, billing_timing: :advance)
    create(:event, organization:, customer:, external_subscription_id: contract.external_id,
      code: billable_metric.code, timestamp: Time.zone.parse("2027-02-05"))
    wallet
    allow(CatalogWallets::ThresholdTopUpService).to receive(:call).and_call_original
    allow(CatalogWallets::OngoingBalance::BuildFeeInputsService).to receive(:call).and_call_original
  end

  def create_card(product, amount, units: nil, billing_timing: :arrears)
    rate_card = create(:rate_card, organization:, product:, billing_timing:, currency: "EUR")
    create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2027-01-01"), rate_properties: {"amount" => amount})
    create(:contract_rate_card, organization:, contract:, rate_card:, units:,
      effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1))
  end

  def create_wallet(cents, **attributes)
    create(:catalog_wallet, organization:, customer:, contract:, balance_cents: cents, **attributes).tap do |created|
      create(:catalog_wallet_transaction, organization:, catalog_wallet: created, credit_amount_cents: cents) if cents.positive?
    end
  end

  def wrap_estimate
    allow(CatalogWallets::OngoingBalance::EstimateService).to receive(:call).and_wrap_original do |original, **arguments|
      original.call(**arguments).tap { yield }
    end
  end

  def ongoing_columns(*wallets)
    wallets.map { it.reload.slice(:ongoing_balance_cents, :last_ongoing_balance_sync_at).values }
  end

  def flagged?
    contract.reload.awaiting_wallet_refresh
  end

  it "writes the balance less what the open window's arrears cards will take" do
    expect(result).to be_success
    expect(result.wallets).to eq([wallet])
    expect(wallet.reload).to have_attributes(
      balance_cents: 24_000,
      ongoing_balance_cents: 24_000 - 5_000 - 15_000, # Platform is advance, so never priced.
      last_ongoing_balance_sync_at: Time.current
    )
  end

  it "clears the contract's refresh flag once the lock is released" do
    flags_in_lock = []
    allow(Customers::LockService).to receive(:call).and_wrap_original do |original, **arguments, &block|
      original.call(**arguments) { block.call.tap { flags_in_lock << Contract.find(contract.id).awaiting_wallet_refresh } }
    end

    result

    expect(flags_in_lock).to eq([true])
    expect(flagged?).to be(false)
  end

  it "locks the customer and the wallet rows before writing" do
    allow(Customers::LockService).to receive(:call).and_call_original

    statements = capture_sql { result }

    advisory_lock = statements.index { it.match?(/pg_(try_)?advisory_xact_lock/) }
    row_lock = statements.index { it.match?(/FROM "catalog_wallets".*FOR NO KEY UPDATE/m) }
    first_update = statements.index { it.start_with?('UPDATE "catalog_wallets"') }
    expect(Customers::LockService).to have_received(:call).with(customer_id: contract.customer_id, scope: :catalog_wallet)
    expect([advisory_lock, row_lock, first_update]).to all(be_an(Integer))
    expect(advisory_lock).to be < row_lock
    expect(row_lock).to be < first_update
  end

  context "when the wallet was never refreshed" do
    it "hands the threshold check a wallet that reads the new ongoing balance" do
      result

      expect(CatalogWallets::ThresholdTopUpService).to have_received(:call)
        .with(wallet: having_attributes(last_ongoing_balance_sync_at: Time.current, current_ongoing_balance_cents: 24_000 - 5_000 - 15_000))
    end
  end

  context "when the provider cannot tax the open window" do
    let(:wallet) { create_wallet(24_000, ongoing_balance_cents: 1_000, last_ongoing_balance_sync_at: 1.day.ago) }
    let(:other_wallet) { create_wallet(5_000, ongoing_balance_cents: 2_000, last_ongoing_balance_sync_at: 2.days.ago) }
    let(:integration) { create(:anrok_integration, organization:) }

    before do
      other_wallet
      create(:anrok_customer, integration:, customer:)
      create(:netsuite_collection_mapping, integration:, mapping_type: :fallback_item,
        settings: {external_id: "1", external_account_code: "11", external_name: ""})
      stub_request(:post, "https://api.nango.dev/action/trigger")
        .to_return(body: File.read(Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/failure_response.json")))
    end

    it "returns the failure, writes nothing and keeps the contract flagged" do
      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::ThirdPartyFailure)
      expect(ongoing_columns(wallet, other_wallet)).to eq([[1_000, 1.day.ago], [2_000, 2.days.ago]])
      expect(flagged?).to be(true)
    end

    context "when the provider fails with a transient error" do
      before { stub_request(:post, "https://api.nango.dev/action/trigger").to_raise(Net::ReadTimeout) }

      it "raises it for the job to retry, writes nothing and keeps the contract flagged" do
        expect { result }.to raise_error(Integrations::Aggregator::TimeoutError)
        expect(ongoing_columns(wallet, other_wallet)).to eq([[1_000, 1.day.ago], [2_000, 2.days.ago]])
        expect(flagged?).to be(true)
      end
    end
  end

  context "when the estimate fails" do
    before do
      allow(CatalogWallets::OngoingBalance::EstimateService).to receive(:call).and_return(
        CatalogWallets::OngoingBalance::EstimateService::Result.new
          .third_party_failure!(third_party: "anrok", error_code: "timeout", error_message: "timeout")
      )
    end

    it "returns the failure, writes nothing and keeps the contract flagged" do
      expect(result).to be_failure
      expect(result.error).to have_attributes(third_party: "anrok", error_code: "timeout")
      expect(ongoing_columns(wallet)).to eq([[0, nil]])
      expect(flagged?).to be(true)
    end
  end

  context "when a balance changes during the estimate" do
    let(:other_wallet) { create_wallet(5_000) }

    before do
      other_wallet
      wrap_estimate { CatalogWallet.find(other_wallet.id).update!(balance_cents: 2_000) }
    end

    it "writes no wallet of the contract and keeps it flagged, as the estimate may not include the move" do
      expect(result.wallets).to eq([])
      expect(ongoing_columns(wallet, other_wallet)).to eq([[0, nil], [0, nil]])
      expect(CatalogWallets::ThresholdTopUpService).not_to have_received(:call)
      expect(flagged?).to be(true)
    end
  end

  context "when a wallet is terminated after the estimate" do
    before { wrap_estimate { CatalogWallet.find(wallet.id).update!(terminated_at: Time.current) } }

    it "leaves it untouched and clears the contract's flag" do
      expect(result.wallets).to eq([])
      expect(ongoing_columns(wallet)).to eq([[0, nil]])
      expect(flagged?).to be(false)
    end
  end

  context "when a wallet is created after the estimate" do
    let(:new_wallet) { create_wallet(1_000) }

    before { wrap_estimate { new_wallet } }

    it "leaves it for the next refresh" do
      expect(result.wallets).to eq([wallet])
      expect(ongoing_columns(new_wallet)).to eq([[0, nil]])
    end
  end

  context "with several wallets" do
    before { empty_wallet }

    it "updates each wallet once, the sync time even when the value is unchanged" do
      statements = capture_sql { result }

      expect(statements.grep(/\AUPDATE "catalog_wallets"/).size).to eq(2)
      expect(ongoing_columns(wallet, empty_wallet)).to eq([[4_000, Time.current], [0, Time.current]])
    end

    it "checks the top-up threshold after commit, only for a wallet whose ongoing balance changed" do
      ApplicationRecord.transaction do
        result

        expect(CatalogWallets::ThresholdTopUpService).not_to have_received(:call)
      end

      expect(CatalogWallets::ThresholdTopUpService).to have_received(:call).once
      expect(CatalogWallets::ThresholdTopUpService).to have_received(:call).with(wallet:)
    end
  end

  context "when the first refresh drains a funded wallet" do
    let(:wallet) { create_wallet(20_000) }

    it "checks the top-up threshold" do
      result

      expect(ongoing_columns(wallet)).to eq([[0, Time.current]]) # 20_000 - 5_000 support - 15_000 usage.
      expect(CatalogWallets::ThresholdTopUpService).to have_received(:call).with(wallet:)
    end
  end

  context "when refreshed again with the same value" do
    it "advances the sync time" do
      result
      travel_to(1.hour.from_now)
      described_class.call(contract:, timestamp:)

      expect(ongoing_columns(wallet)).to eq([[4_000, Time.current]])
      expect(CatalogWallets::ThresholdTopUpService).to have_received(:call).once
    end
  end

  context "with versioning", versioning: true do
    context "when the ongoing balance is unchanged" do
      let(:wallet) { create_wallet(24_000, ongoing_balance_cents: 4_000, last_ongoing_balance_sync_at: 1.day.ago) }

      it "adds no version and still moves the sync time" do
        expect { result }.not_to change { wallet.versions.count }
        expect(ongoing_columns(wallet)).to eq([[24_000 - 5_000 - 15_000, Time.current]])
        expect(result.wallets.sole.last_ongoing_balance_sync_at).to eq(Time.current)
        expect(CatalogWallets::ThresholdTopUpService).not_to have_received(:call)
      end
    end

    context "when the ongoing balance changes" do
      let(:wallet) { create_wallet(30_000, ongoing_balance_cents: 30_000, last_ongoing_balance_sync_at: 1.day.ago) }

      it "adds one version, for the balance only" do
        expect { result }.to change { wallet.versions.count }.by(1)
        expect(ongoing_columns(wallet)).to eq([[30_000 - 5_000 - 15_000, Time.current]])
        expect(wallet.versions.last.changeset.keys).to include("ongoing_balance_cents")
        expect(wallet.versions.last.changeset.keys).not_to include("last_ongoing_balance_sync_at")
        expect(CatalogWallets::ThresholdTopUpService).to have_received(:call).once.with(wallet:)
      end
    end
  end

  context "with a terminated wallet" do
    let(:terminated_wallet) { create_wallet(1_000, terminated_at: 1.day.ago) }

    before { terminated_wallet }

    it "leaves it untouched" do
      expect(result.wallets).to eq([wallet])
      expect(ongoing_columns(terminated_wallet)).to eq([[0, nil]])
    end

    context "with a deleted wallet" do
      let(:deleted_wallet) { create_wallet(1_000, deleted_at: 1.day.ago) }

      before { deleted_wallet }

      it "leaves them untouched" do
        expect(result.wallets).to eq([wallet])
        expect(ongoing_columns(terminated_wallet, CatalogWallet.unscoped.find(deleted_wallet.id))).to eq([[0, nil], [0, nil]])
      end
    end
  end

  context "with only a wallet on another contract of the customer" do
    let(:wallet) { create(:catalog_wallet, organization:, customer:, contract: create(:contract, organization:, customer:), balance_cents: 5_000) }

    it "prices nothing and clears the contract's flag" do
      expect(result.wallets).to eq([])
      expect(CatalogWallets::OngoingBalance::BuildFeeInputsService).not_to have_received(:call)
      expect(ongoing_columns(wallet)).to eq([[0, nil]])
      expect(flagged?).to be(false)
    end
  end

  context "with only a terminated wallet" do
    let(:wallet) { create_wallet(1_000, terminated_at: 1.day.ago) }

    it "prices nothing and clears the contract's flag" do
      expect(result.wallets).to eq([])
      expect(CatalogWallets::OngoingBalance::BuildFeeInputsService).not_to have_received(:call)
      expect(ongoing_columns(wallet)).to eq([[0, nil]])
      expect(flagged?).to be(false)
    end
  end

  %i[draft pending canceled].each do |status|
    context "with a #{status} contract" do
      let(:contract) { create(:contract, status, organization:, customer:, awaiting_wallet_refresh: true, started_at: Time.zone.parse("2027-01-01")) }

      it "leaves its wallets untouched and clears its flag" do
        expect(result.wallets).to eq([])
        expect(CatalogWallets::OngoingBalance::BuildFeeInputsService).not_to have_received(:call)
        expect(ongoing_columns(wallet)).to eq([[0, nil]])
        expect(flagged?).to be(false)
      end
    end
  end

  context "with a terminated contract" do
    let(:contract) do
      create(:contract, :terminated, organization:, customer:, started_at: Time.zone.parse("2027-01-01"),
        ended_at: Time.zone.parse("2027-02-01"), terminated_at: Time.zone.parse("2027-02-01"))
    end
    let(:draft) { create(:invoice, :draft, organization:, customer:, total_amount_cents: 5_000, taxes_amount_cents: 0) }

    before do
      create(:billing_operation, organization:, customer:, invoice: draft, contract_rate_card: support_card,
        target_cycle_started_at: Time.zone.parse("2027-01-01"), coverage_started_at: Time.zone.parse("2027-01-01"),
        coverage_ended_at: Time.zone.parse("2027-02-01"))
      create(:fee, invoice: draft, organization:, subscription: nil, fee_type: :product, contract:,
        invoiceable: support_card.rate_card.product, contract_rate_card: support_card, rate_card_rate: support_card.rate_card.rates.sole,
        amount_cents: 5_000, precise_amount_cents: 5_000, taxes_amount_cents: 0, taxes_precise_amount_cents: 0,
        properties: {"from_datetime" => Time.zone.parse("2027-01-01").iso8601(6)})
    end

    it "refreshes its live wallet from its drafts" do
      expect(result.wallets).to eq([wallet])
      expect(ongoing_columns(wallet)).to eq([[24_000 - 5_000, Time.current]])
    end
  end
end
