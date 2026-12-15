# frozen_string_literal: true

require "rails_helper"

RSpec.describe ContractRateCards::DestroyService do
  subject(:result) { described_class.call(contract_rate_card:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:contract) { create(:contract, :pending, organization:, customer:) }
  let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:) }

  let(:activity_log_calls) { [] }

  before do
    allow(Utils::ActivityLog).to receive(:produce) do |*args, **kwargs, &block|
      activity_log_calls << {args:, kwargs:, block:}
    end
  end

  it "discards the card and its phases and overrides" do
    override = create(:rate_override, organization:)
    phase = create(:rate_phase, :contract_level, organization:, contract_rate_card:, rate_override: override)

    expect(result).to be_success
    expect(contract_rate_card.reload.discarded?).to be(true)
    expect(phase.reload.discarded?).to be(true)
    expect(override.reload.discarded?).to be(true)
  end

  it "publishes one legacy contract_rate_card.deleted pair without a snapshot" do
    override = create(:rate_override, organization:)
    phase = create(:rate_phase, :contract_level, organization:, contract_rate_card:, rate_override: override)

    expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with(
      "contract_rate_card.deleted",
      contract_rate_card
    )
    expect(Utils::ActivityLog).to have_received(:produce).with(
      contract_rate_card,
      "contract_rate_card.deleted",
      after_commit: true
    )
    activity_call = activity_log_calls.sole
    expect(activity_call.fetch(:block)).to be_a(Proc)
    expect(activity_call.fetch(:kwargs)).to eq(after_commit: true)
    expect(phase.reload).to be_discarded
    expect(override.reload).to be_discarded
    expect(contract_rate_card.reload.rate_phases).to be_empty
    serialized_card = ::V2::ContractAppliedRateCardSerializer.new(contract_rate_card, root_name: "contract_rate_card").serialize
    expect(serialized_card).not_to have_key(:rate_phases_count)
    expect(serialized_card).not_to have_key(:rate_phases)
  end

  it "supports suppressing the card event pair for a caller-owned cascade" do
    override = create(:rate_override, organization:)
    phase = create(:rate_phase, :contract_level, organization:, contract_rate_card:, rate_override: override)

    expect do
      described_class.call(contract_rate_card:, emit_events: false)
    end.not_to have_enqueued_job(SendWebhookJob)
    expect(activity_log_calls.map { |call| call[:args][1] }).not_to include("contract_rate_card.deleted", "contract_rate_card.updated")
    expect(phase.reload).to be_discarded
    expect(override.reload).to be_discarded
  end

  context "when the contract is locked (active)" do
    let(:contract) { create(:contract, organization:, customer:) }

    it "fails with a contract_locked error" do
      expect(result).not_to be_success
      expect(result.error.messages[:contract]).to eq(["contract_locked"])
      expect(activity_log_calls).to be_empty
    end
  end

  context "when the clock activated the contract since it was loaded" do
    before do
      contract_rate_card
      Contract.where(id: contract.id).update_all(status: :active) # rubocop:disable Rails/SkipsModelValidations
    end

    it "fails with a contract_locked error and keeps the card" do
      expect(result.error.messages[:contract]).to eq(["contract_locked"])
      expect(contract_rate_card.reload).not_to be_discarded
    end
  end

  context "when the surrounding transaction rolls back", :capture_kafka_messages do
    let(:override) { create(:rate_override, organization:) }
    let(:phase) { create(:rate_phase, :contract_level, organization:, contract_rate_card:, rate_override: override) }

    before do
      phase
      allow(Utils::ActivityLog).to receive(:produce).and_call_original
      allow(Utils::ActivityLog).to receive(:available?).and_return(true)
    end

    it "restores the card hierarchy and suppresses both event channels", transaction: false do
      expect do
        ActiveRecord::Base.transaction do
          result
          raise ActiveRecord::Rollback
        end
      end.not_to have_enqueued_job(SendWebhookJob)

      expect(kafka_messages).to be_empty
      expect(contract_rate_card.reload).not_to be_discarded
      expect(phase.reload).not_to be_discarded
      expect(override.reload).not_to be_discarded
    end
  end

  context "when a contract credit allocation names the card's slice" do
    let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
    let(:phase) { create(:rate_phase, :contract_level, organization:, contract_rate_card:) }
    let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
    let(:allocation) do
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: wallet, product: contract_rate_card.rate_card.product)
    end

    before do
      phase
      allocation
    end

    it "fails with an attached_to_credit_allocations error and keeps the card" do
      expect(result).not_to be_success
      expect(result.error.messages).to eq(rate_card: ["attached_to_credit_allocations"])
      expect(contract_rate_card.reload).not_to be_discarded
      expect(phase.reload).not_to be_discarded
      expect(activity_log_calls).to be_empty
    end

    context "when the caller turns the check off" do
      subject(:result) { described_class.call(contract_rate_card:, check_credit_allocations: false) }

      it "discards the card without reading the credit allocations" do
        statements = capture_sql { result }

        expect(result).to be_success
        expect(contract_rate_card.reload).to be_discarded
        expect(statements).not_to include(a_string_matching(/FROM "catalog_wallet_credit_allocations"/))
      end
    end

    context "when the credit allocation is deleted" do
      let(:allocation) do
        create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: wallet, product: contract_rate_card.rate_card.product,
          deleted_at: Time.current)
      end

      it "discards the card" do
        expect(result).to be_success
        expect(contract_rate_card.reload).to be_discarded
      end
    end

    context "when the wallet is deleted" do
      let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:, deleted_at: Time.current) }

      it "discards the card" do
        expect(result).to be_success
        expect(contract_rate_card.reload).to be_discarded
      end
    end

    context "when the wallet belongs to another contract" do
      let(:wallet) { create(:catalog_wallet, organization:, customer:) }

      it "discards the card" do
        expect(result).to be_success
        expect(contract_rate_card.reload).to be_discarded
      end
    end

    context "when the credit allocation is an ongoing_balance credit allocation" do
      let(:allocation) { create(:catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet: wallet) }

      it "discards the card" do
        expect(result).to be_success
        expect(contract_rate_card.reload).to be_discarded
      end
    end

    context "when catalog_wallets is off" do
      let(:organization) { create(:organization, feature_flags: %w[product_catalog]) }

      it "discards the card" do
        expect(result).to be_success
        expect(contract_rate_card.reload).to be_discarded
      end
    end

    context "when the card prices a filter of that product" do
      let(:product_filter) { create(:product_filter, organization:) }
      let(:rate_card) { create(:rate_card, organization:, product: product_filter.product, product_filter:) }
      let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card:) }

      it "discards the card" do
        expect(result).to be_success
        expect(contract_rate_card.reload).to be_discarded
      end

      context "when the credit allocation names that filter" do
        let(:allocation) do
          create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: wallet, product: nil, product_filter:)
        end

        it "fails with an attached_to_credit_allocations error and keeps the card" do
          expect(result.error.messages).to eq(rate_card: ["attached_to_credit_allocations"])
          expect(contract_rate_card.reload).not_to be_discarded
        end
      end
    end
  end

  context "when the card is missing" do
    let(:contract_rate_card) { nil }

    it "returns a not found failure" do
      expect(result).not_to be_success
      expect(result.error.resource).to eq("applied_rate_card")
    end
  end

  context "when a concurrent request removed the card first" do
    before { ContractRateCard.find(contract_rate_card.id).discard! }

    it "returns a not found failure" do
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.resource).to eq("applied_rate_card")
    end
  end
end
