# frozen_string_literal: true

require "rails_helper"

RSpec.describe ContractRateCards::CreateService do
  subject(:result) { described_class.call(contract:, params:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:, currency: "EUR") }
  let_it_be(:rate_card) { create(:rate_card, organization:, currency: "EUR") }

  let(:catalog_plan) { nil }
  let(:contract) { create(:contract, :pending, organization:, customer:, catalog_plan:) }
  let(:params) { {rate_card_code: rate_card.code, units: "10"} }

  it "attaches the rate card with a default terminal phase" do
    expect(result).to be_success

    card = result.contract_rate_card
    expect(card.contract).to eq(contract)
    expect(card.rate_card).to eq(rate_card)
    expect(card.terms.sole).to have_attributes(units: 10, effective_date: card.effective_date)
    expect(card.effective_date).to eq(contract.started_at.in_time_zone(customer.applicable_timezone).to_date)
    expect(card.billing_anchor_date).to eq(contract.effective_billing_anchor_date)
    expect(card.next_billing_at).to be_nil
    expect(card.billing_scope).to eq("cycle")
    expect(card.added_to_active_contract_at).to be_nil
    expect(card.rate_phases.sole.code).to eq("default")
  end

  describe "billing timezone" do
    let(:billing_entity) { create(:billing_entity, organization:, timezone: "Asia/Tokyo") }
    let(:customer) { create(:customer, organization:, billing_entity:, currency: "EUR", timezone: "Europe/Paris") }
    let(:contract) { create(:contract, :pending, organization:, customer:, started_at:) }
    let(:started_at) { Time.utc(2026, 10, 1, 22, 30) }

    it "derives the new card's dates in the captured customer timezone" do
      expect(result).to be_success
      expect(result.contract_rate_card.reload).to have_attributes(
        billing_timezone: "Europe/Paris",
        effective_date: Date.new(2026, 10, 2),
        billing_anchor_date: Date.new(2026, 10, 2)
      )
    end

    context "when the customer has no timezone" do
      let(:customer) { create(:customer, organization:, billing_entity:, currency: "EUR", timezone: nil) }
      let(:started_at) { Time.utc(2026, 10, 1, 18) }

      it "derives the new card's dates in the captured billing entity timezone" do
        expect(result).to be_success
        expect(result.contract_rate_card.reload).to have_attributes(
          billing_timezone: "Asia/Tokyo",
          effective_date: Date.new(2026, 10, 2),
          billing_anchor_date: Date.new(2026, 10, 2)
        )
      end
    end
  end

  context "when the rate card has a price" do
    let(:contract) do
      create(
        :contract, :pending, organization:, customer:, catalog_plan:,
        started_at: Time.utc(2026, 1, 15, 14, 30),
        billing_anchor_date: Date.new(2026, 1, 1)
      )
    end

    around { |example| travel_to(Time.utc(2026, 1, 1)) { example.run } }

    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2025, 1, 1))
    end

    it "sets the clock to the first priced arrears obligation" do
      expect(result).to be_success
      expect(result.contract_rate_card.next_billing_at).to eq(Time.utc(2026, 2, 1))
      expect(result.contract_rate_card.billing_operations).to be_empty
    end

    context "when the first phase sets a weekly interval" do
      let(:params) do
        super().merge(rate_phases: [
          {code: "ramp", position: 1, billing_interval_cycle_count: 3,
           rate_override: {rate_model: "standard", rate_properties: {amount: "2"}, billing_interval_count: 1, billing_interval_unit: "week"}},
          {code: "steady", position: 2}
        ])
      end

      it "uses the saved phase to set the arrears clock" do
        expect(result).to be_success
        expect(result.contract_rate_card.reload).to have_attributes(
          billing_anchor_date: Date.new(2026, 1, 1),
          next_billing_at: Time.utc(2026, 1, 22) # The first weekly period starts on January 15.
        )
      end
    end
  end

  context "when billing_scope is explicitly nil" do
    let(:params) { super().merge(billing_scope: nil) }

    it "uses cycle billing and keeps the other supplied attributes" do
      expect(result).to be_success
      expect(result.contract_rate_card.billing_scope).to eq("cycle")
      expect(result.contract_rate_card.terms.sole.units).to eq(10)
    end
  end

  context "when units are omitted" do
    let(:params) { {rate_card_code: rate_card.code} }

    it "does not create a units row" do
      expect(result.contract_rate_card.terms).to be_empty
    end
  end

  context "when units are explicitly nil" do
    let(:params) { {rate_card_code: rate_card.code, units: nil} }

    it "does not create a units row" do
      expect(result.contract_rate_card.terms).to be_empty
    end
  end

  context "when units are zero" do
    let(:params) { {rate_card_code: rate_card.code, units: "0"} }

    it "persists the zero quantity" do
      expect(result.contract_rate_card.terms.sole.units).to eq(0)
    end
  end

  context "when units are negative" do
    let(:params) { {rate_card_code: rate_card.code, units: "-1"} }

    it "fails on units and rolls back the card and its phases" do
      expect { result }.not_to change(ContractRateCard, :count)
      expect(result.error.messages[:units]).to be_present
    end
  end

  context "when units are non-numeric" do
    let(:params) { {rate_card_code: rate_card.code, units: "not-a-number"} }

    it "fails with a units validation error" do
      expect(result).not_to be_success
      expect(result.error.messages[:units]).to be_present
    end
  end

  it "publishes one contract_rate_card.created pair after creating its phase" do
    expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with do |*args|
      expect(args).to eq(["contract_rate_card.created", result.contract_rate_card])
    end

    card = result.contract_rate_card
    expect(Utils::ActivityLog).to have_produced("contract_rate_card.created").with(card).after_commit
    expect(Utils::ActivityLog).not_to have_produced("contract_rate_card.updated")
  end

  context "when a billing_anchor_date is provided" do
    let(:params) { super().merge(billing_anchor_date: "2026-03-01") }

    it "uses it over the contract anchor" do
      expect(result.contract_rate_card.billing_anchor_date).to eq(Date.new(2026, 3, 1))
    end
  end

  context "when the billing_anchor_date is malformed" do
    let(:params) { super().merge(billing_anchor_date: "not-a-date") }

    it "fails with an invalid value error" do
      expect(result).not_to be_success
      expect(result.error.messages[:billing_anchor_date]).to eq(["value_is_invalid"])
    end
  end

  context "when rate_phases are provided" do
    let(:params) do
      super().merge(rate_phases: [
        {code: "ramp", position: 1, billing_interval_cycle_count: 3},
        {code: "steady", position: 2}
      ])
    end

    it "materializes the provided sequence" do
      expect(result).to be_success
      expect(result.contract_rate_card.rate_phases.order(:position).map(&:code)).to eq(%w[ramp steady])
    end

    it "emits only the owning card pair for nested phase creation" do
      expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).exactly(1).times
      expect(Utils::ActivityLog).to have_produced("contract_rate_card.created").with(result.contract_rate_card).after_commit
      expect(Utils::ActivityLog).not_to have_produced("contract_rate_card.updated")
    end
  end

  context "with a priced metered advance rate card" do
    let(:rate_card) { create(:rate_card, :advance, organization:, currency: "EUR") }

    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: contract.started_at.beginning_of_day)
    end

    it "attaches the priced metered advance rate card" do
      expect(result).to be_success
      expect(result.contract_rate_card).to be_persisted
      expect(result.contract_rate_card).to have_attributes(contract:, rate_card:)
      expect(result.contract_rate_card.next_billing_at).to be_nil
      expect(result.contract_rate_card.billing_operations).to be_empty
    end
  end

  context "when the contract is active" do
    # 20:00 UTC on Nov 10 is already Nov 11 in Tokyo.
    let(:now) { Time.utc(2026, 11, 10, 20) }
    let(:customer) { create(:customer, organization:, currency: "EUR", timezone: "Asia/Tokyo") }
    let(:contract) { create(:contract, organization:, customer:, catalog_plan:, started_at: Time.utc(2026, 9, 1)) }
    let(:sibling) { create(:contract_rate_card, organization:, contract:, rate_card: create(:rate_card, organization:, currency: "EUR")) }

    around { |example| travel_to(now) { example.run } }

    before { sibling }

    it "starts the card today in the customer's timezone" do
      expect { result }.not_to change { [contract.reload.attributes, sibling.reload.attributes] }

      expect(result).to be_success
      expect(result.contract_rate_card).to have_attributes(
        effective_date: Date.new(2026, 11, 11),
        billing_anchor_date: contract.effective_billing_anchor_date,
        added_to_active_contract_at: now
      )
      expect(result.contract_rate_card.terms.sole).to have_attributes(units: 10, effective_date: Date.new(2026, 11, 11))
      expect(result.contract_rate_card.rate_phases.sole.code).to eq("default")
    end

    context "when the customer's timezone changed after the contract's cards were created" do
      let(:sibling) do
        create(:contract_rate_card, organization:, contract:, billing_timezone: "America/New_York",
          effective_date: Date.new(2026, 8, 31), rate_card: create(:rate_card, organization:, currency: "EUR"))
      end

      it "starts the new card in the customer's current timezone and leaves the others in theirs" do
        expect { result }.not_to change { sibling.reload.attributes }

        # 20:00 UTC on Nov 10 is Nov 11 in Tokyo, and still Nov 10 in New York.
        expect(result.contract_rate_card).to have_attributes(billing_timezone: "Asia/Tokyo", effective_date: Date.new(2026, 11, 11))
        expect(sibling.reload).to have_attributes(billing_timezone: "America/New_York", effective_date: Date.new(2026, 8, 31))
      end

      context "with a start_date before the contract's start in the current timezone" do
        let(:params) { super().merge(start_date: "2026-08-31") }

        it "starts the card on the contract's start in that timezone" do
          # The contract starts at 00:00 UTC on Sep 1: 09:00 on Sep 1 in Tokyo, Aug 31 in New York.
          expect(result.contract_rate_card).to have_attributes(billing_timezone: "Asia/Tokyo", effective_date: Date.new(2026, 9, 1))
        end
      end
    end

    context "when start_date is explicitly nil" do
      let(:params) { super().merge(start_date: nil) }

      it "starts the card today" do
        expect(result.contract_rate_card.effective_date).to eq(Date.new(2026, 11, 11))
      end
    end

    context "with a past start_date" do
      let(:params) { super().merge(start_date: "2026-10-15") }

      it "starts the card on it" do
        expect(result.contract_rate_card.effective_date).to eq(Date.new(2026, 10, 15))
      end
    end

    context "with a start_date before the contract start" do
      # 20:00 UTC on Aug 31 is already Sep 1 in Tokyo: the contract starts on Sep 1.
      let(:contract) { create(:contract, organization:, customer:, catalog_plan:, started_at: Time.utc(2026, 8, 31, 20)) }
      let(:params) { super().merge(start_date: "2026-08-31") }

      it "starts the card on the contract's start day" do
        expect(result).to be_success
        expect(result.contract_rate_card.effective_date).to eq(Date.new(2026, 9, 1))
      end

      context "when the card starts on the contract's start day" do
        let(:params) { super().merge(start_date: "2026-09-01") }

        it "starts the card on it" do
          expect(result.contract_rate_card.effective_date).to eq(Date.new(2026, 9, 1))
        end
      end
    end

    context "with a future start_date" do
      let(:params) { super().merge(start_date: "2027-01-15") }

      it "starts the card on it" do
        expect(result.contract_rate_card.effective_date).to eq(Date.new(2027, 1, 15))
      end
    end

    context "with a start_date on or after the contract's planned end" do
      # Midnight of Jan 1 in Tokyo is Dec 31, 15:00 UTC: the card would start as the contract ends.
      let(:contract) do
        create(:contract, organization:, customer:, catalog_plan:, started_at: Time.utc(2026, 9, 1), ended_at: Time.utc(2026, 12, 31, 15))
      end
      let(:rate_card) { create(:rate_card, organization:, currency: "EUR", product: create(:product, :fixed, organization:)) }
      let(:params) { super().merge(start_date: "2027-01-01") }

      before { create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 1)) }

      it "attaches the card without a billing clock until the end moves past its start" do
        expect { result }.not_to have_enqueued_job(BillingOperations::ScheduleJob)
        expect(result).to be_success
        expect(result.contract_rate_card).to have_attributes(effective_date: Date.new(2027, 1, 1), next_billing_at: nil)
        expect(result.contract_rate_card.billing_operations).to be_empty
      end

      context "when the card starts the day before" do
        let(:params) { super().merge(start_date: "2026-12-31") }

        it "attaches the card with a billing clock" do
          expect(result.contract_rate_card).to have_attributes(effective_date: Date.new(2026, 12, 31), next_billing_at: Time.utc(2026, 12, 31, 15))
        end
      end
    end

    context "with a billing_anchor_date" do
      let(:params) { super().merge(billing_anchor_date: "2026-11-20") }

      it "uses it over the contract anchor" do
        expect(result.contract_rate_card.billing_anchor_date).to eq(Date.new(2026, 11, 20))
      end
    end

    ["not-a-date", "2026-11-15T10:00:00Z", "2026-02-30", "20261115", 20261115].each do |start_date|
      context "with a start_date of #{start_date.inspect}" do
        let(:params) { super().merge(start_date:) }

        it "fails with an invalid value error and saves nothing" do
          expect { result }.not_to change(ContractRateCard, :count)
          expect(result.error.messages[:start_date]).to eq(["value_is_invalid"])
        end
      end
    end

    context "when rate_phases are provided" do
      let(:params) do
        super().merge(rate_phases: [
          {code: "ramp", position: 1, billing_interval_cycle_count: 3},
          {code: "steady", position: 2}
        ])
      end

      it "creates them with the card, which stays locked afterwards" do
        expect(result).to be_success
        expect(result.contract_rate_card.rate_phases.map(&:code)).to eq(%w[ramp steady])

        edit = RatePhases::CreateService.call(contract_rate_card: result.contract_rate_card, params: {code: "later"})
        expect(edit.error.messages[:rate_phase]).to eq(["contract_locked"])
      end
    end

    context "when a phase is invalid" do
      let(:params) { super().merge(rate_phases: [{code: "ramp", position: 1, billing_interval_cycle_count: 3}]) }

      it "saves nothing" do
        expect { result }.not_to change(ContractRateCard, :count)
        expect(result.error.messages[:rate_phases]).to eq(["last_phase_must_be_indefinite"])
      end
    end

    context "when the product slice is already priced" do
      let(:sibling) do
        create(:contract_rate_card, organization:, contract:, rate_card: create(:rate_card, organization:, currency: "EUR", product: rate_card.product))
      end

      it "fails with a product_already_priced error" do
        expect { result }.not_to change(ContractRateCard, :count)
        expect(result.error.messages[:rate_card]).to eq(["product_already_priced"])
      end
    end

    context "with a fixed card billed in advance" do
      let(:rate_card) { create(:rate_card, :advance, organization:, currency: "EUR", product: create(:product, :fixed, organization:)) }

      before { create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 1)) }

      it "schedules the cycle in progress, already due, after commit" do
        expect { result }.to have_enqueued_job_after_commit(BillingOperations::ScheduleJob).with(customer.id)
        # Tokyo midnight of Nov 11: the card's start, so its first cycle is due at once.
        expect(result.contract_rate_card.next_billing_at).to eq(Time.utc(2026, 11, 10, 15))
        expect(result.contract_rate_card.billing_operations).to be_empty
      end

      context "when the card starts in a later cycle" do
        let(:params) { super().merge(start_date: "2027-01-15") }

        it "schedules nothing yet" do
          expect { result }.not_to have_enqueued_job(BillingOperations::ScheduleJob)
          expect(result.contract_rate_card.next_billing_at).to eq(Time.utc(2027, 1, 14, 15)) # Jan 15 00:00 in Tokyo, the card's start
        end
      end
    end

    context "when the contract is terminated before the lock is taken" do
      before do
        allow(contract).to receive(:lock!).and_wrap_original do |original, *args|
          Contract.find(contract.id).update!(status: :terminated, terminated_at: Time.current)
          original.call(*args)
        end
      end

      it "fails with a contract_locked error and saves nothing" do
        expect { result }.not_to change(ContractRateCard, :count)
        expect(result.error.messages[:contract]).to eq(["contract_locked"])
      end
    end

    context "when the billing-schedule lock is held" do
      before { allow(Customers::LockService).to receive(:call!).and_raise(BaseLockService::FailedToAcquireLock, "Failed to acquire lock") }

      it "fails with a lock acquisition failure and saves nothing" do
        expect { result }.not_to change(ContractRateCard, :count)
        expect(result.error).to be_a(BaseService::LockAcquisitionFailure)
      end
    end

    context "with a fixed card billed in arrears" do
      let(:rate_card) { create(:rate_card, organization:, currency: "EUR", product: create(:product, :fixed, organization:)) }

      before { create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 1)) }

      it "leaves the cycle in progress to its end" do
        expect { result }.not_to have_enqueued_job(BillingOperations::ScheduleJob)
        expect(result.contract_rate_card.next_billing_at).to eq(Time.utc(2026, 11, 30, 15)) # Dec 1 00:00 in Tokyo, end of the cycle holding the Nov 11 start
      end

      context "with a past start_date" do
        let(:params) { super().merge(start_date: "2026-09-15") }

        it "starts the clock at the first elapsed cycle and schedules the catch-up after commit" do
          expect { result }.to have_enqueued_job_after_commit(BillingOperations::ScheduleJob).with(customer.id)
          # The Sep 15 cycle closes on the contract anchor, Oct 1, at Tokyo midnight.
          expect(result.contract_rate_card.next_billing_at).to eq(Time.utc(2026, 9, 30, 15))
        end
      end

      context "with a billing-cycle credit allocation on the card's product" do
        let(:params) { super().merge(start_date: "2026-09-15") }
        let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
        let(:credit_allocation) { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, product: rate_card.product) }
        let(:other_credit_allocation) { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, product: sibling.rate_card.product) }

        before do
          credit_allocation
          other_credit_allocation
        end

        it "leaves the grant dates unset without catalog wallets" do
          expect { result }.not_to have_enqueued_job(CatalogWallets::SettleDueGrantsJob)
          expect(credit_allocation.reload.next_grant_at).to be_nil
        end

        context "when catalog wallets are enabled" do
          let(:organization) { create(:organization, feature_flags: %w[catalog_wallets]) }

          it "grants from the card's first elapsed cycle, after commit" do
            expect { result }.to have_enqueued_job_after_commit(CatalogWallets::SettleDueGrantsJob).with(catalog_wallet.id)
            expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 9, 14, 15)) # Sep 15 00:00 in Tokyo: the card's start opens its first cycle
            expect(other_credit_allocation.reload.next_grant_at).to be_nil
          end
        end
      end
    end
  end

  context "when a plan-less contract waiting for its first card has ended" do
    let(:contract) do
      create(:contract, :pending, organization:, customer:, catalog_plan: nil, started_at: 1.month.ago, ended_at:)
    end
    let(:ended_at) { 1.minute.ago }

    it "refuses the card, which would start and bill the ended contract" do
      expect(result.error.messages).to eq(ended_at: ["already_ended"])
      expect(contract.applied_rate_cards).to be_empty
    end

    context "when its end is still ahead" do
      let(:ended_at) { 1.day.from_now }

      it "attaches the card" do
        expect(result).to be_success
      end
    end
  end

  it "takes no billing-schedule lock for a pending contract" do
    allow(Customers::LockService).to receive(:call!).and_call_original

    expect(result).to be_success
    expect(Customers::LockService).not_to have_received(:call!)
  end

  context "when the pending contract is activated before the lock is taken" do
    before do
      allow(contract).to receive(:with_lock).and_wrap_original do |original, *args, &block|
        Contract.find(contract.id).update!(status: :active)
        original.call(*args, &block)
      end
    end

    it "fails with a contract_locked error rather than add the card from today" do
      expect { result }.not_to change(ContractRateCard, :count)
      expect(result.error.messages[:contract]).to eq(["contract_locked"])
    end
  end

  context "when a start_date is given for a pending contract" do
    # 20:00 UTC on Feb 28 is already Mar 1 in Tokyo: the contract starts on Mar 1.
    let(:customer) { create(:customer, organization:, currency: "EUR", timezone: "Asia/Tokyo") }
    let(:contract) { create(:contract, :pending, organization:, customer:, catalog_plan:, started_at: Time.utc(2027, 2, 28, 20)) }
    let(:params) { super().merge(start_date: "2027-03-15") }

    around { |example| travel_to(Time.utc(2026, 11, 10)) { example.run } }

    it "starts the card on it, as a card of the contract rather than an addition" do
      expect(result).to be_success
      expect(result.contract_rate_card).to have_attributes(effective_date: Date.new(2027, 3, 15), next_billing_at: nil)
      expect(result.contract_rate_card.terms.sole.effective_date).to eq(Date.new(2027, 3, 15))
    end

    it "keeps the card editable" do
      expect(ContractRateCard.find(result.contract_rate_card.id).edit_error_code).to be_nil
    end

    context "when it is before the contract start" do
      let(:params) { super().merge(start_date: "2027-02-28") }

      it "starts the card on the contract's start day" do
        expect(result.contract_rate_card.effective_date).to eq(Date.new(2027, 3, 1))
      end
    end

    context "when it is on or after the contract's planned end" do
      let(:contract) do
        create(:contract, :pending, organization:, customer:, catalog_plan:, started_at: Time.utc(2027, 2, 28, 20), ended_at: Time.utc(2027, 3, 14, 15))
      end
      let(:rate_card) { create(:rate_card, organization:, currency: "EUR", product: create(:product, :fixed, organization:)) }

      before { create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 1)) }

      it "attaches the card without a billing clock" do
        expect(result).to be_success
        expect(result.contract_rate_card).to have_attributes(effective_date: Date.new(2027, 3, 15), next_billing_at: nil)
        expect(result.contract_rate_card.billing_operations).to be_empty
      end
    end
  end

  context "when active contracts are not accepted" do
    subject(:result) { described_class.call(contract:, params:, accept_active_contract: false) }

    let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }

    it "fails with a contract_locked error" do
      expect { result }.not_to change(ContractRateCard, :count)
      expect(result.error.messages[:contract]).to eq(["contract_locked"])
    end
  end

  %i[terminated canceled].each do |status|
    context "when the contract is #{status}" do
      let(:contract) { create(:contract, status, organization:, customer:, catalog_plan:) }

      it "fails with a contract_locked error" do
        expect { result }.not_to change(ContractRateCard, :count)
        expect(result.error.messages[:contract]).to eq(["contract_locked"])
      end
    end
  end

  context "when the rate card does not exist" do
    let(:params) { {rate_card_code: "unknown"} }

    it "returns a not found failure" do
      expect(result).not_to be_success
      expect(result.error.resource).to eq("rate_card")
    end
  end

  context "when the contract stores another currency than its customer's" do
    let(:contract) { create(:contract, :pending, organization:, customer:, currency: "USD") }

    it "accepts only cards in the contract's currency" do
      usd_card = create(:rate_card, organization:, currency: "USD")

      expect(described_class.call(contract:, params: {rate_card_code: usd_card.code})).to be_success
      expect(described_class.call(contract:, params: {rate_card_code: rate_card.code}).error.messages)
        .to eq(currency: ["currency_does_not_match"])
    end
  end

  context "when the contract's currency changed since it was loaded" do
    let(:contract) { create(:contract, :pending, organization:, customer:, currency: "EUR") }

    before { Contract.find(contract.id).update!(currency: "USD") }

    it "compares the card with the current currency" do
      expect(result).not_to be_success
      expect(result.error.messages).to eq(currency: ["currency_does_not_match"])
      expect(contract.applied_rate_cards.reload).to be_empty
    end
  end

  context "when the card currency does not match the contract currency" do
    let(:rate_card) { create(:rate_card, organization:, currency: "USD") }

    it "fails with a currency mismatch error" do
      expect(result).not_to be_success
      expect(result.error.messages[:currency]).to eq(["currency_does_not_match"])
    end
  end

  context "when the contract prices through a plan" do
    let(:catalog_plan) { create(:catalog_plan, organization:, currency: "EUR") }

    it "matches the currency against the plan" do
      expect(result).to be_success
    end
  end

  context "when the product slice is already priced" do
    before { create(:contract_rate_card, organization:, contract:, rate_card: create(:rate_card, organization:, currency: "EUR", product: rate_card.product)) }

    it "fails with a product_already_priced error" do
      expect(result).not_to be_success
      expect(result.error.messages[:rate_card]).to eq(["product_already_priced"])
    end
  end
end
