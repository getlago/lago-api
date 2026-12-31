# frozen_string_literal: true

require "rails_helper"

RSpec.describe Contracts::ActivateService do
  subject(:result) { described_class.call(contract:, timestamp:) }

  let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }
  let(:customer) { create(:customer, organization:) }
  let(:started_at) { Time.zone.parse("2026-09-30T00:00:00Z") }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:contract) { create(:contract, :pending, organization:, customer:, catalog_plan:, started_at:) }
  let(:timestamp) { started_at }

  it "activates a pending contract whose start has arrived" do
    expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("contract.started", contract)
    expect(result).to be_success
    expect(contract.reload).to be_active
    expect(Utils::ActivityLog).to have_produced("contract.started").with(contract).after_commit
  end

  it "publishes started only once across repeated activation attempts" do
    expect { described_class.call(contract:, timestamp:) }.to have_enqueued_job_after_commit(SendWebhookJob).with("contract.started", contract)

    expect { described_class.call(contract:, timestamp:) }.not_to have_enqueued_job(SendWebhookJob)
    expect(Utils::ActivityLog).to have_produced("contract.started").with(contract).after_commit.once
  end

  context "without a plan" do
    let(:catalog_plan) { nil }

    it "leaves it pending without any rate card" do
      expect { result }.not_to have_enqueued_job(SendWebhookJob)
      expect(result).to be_success
      expect(result.contract).to eq(contract)
      expect(contract.reload).to be_pending
      expect(Utils::ActivityLog).not_to have_produced("contract.started")
    end

    context "with a rate card" do
      let!(:contract_rate_card) { create(:contract_rate_card, organization:, contract:) }

      it "activates it" do
        expect(result).to be_success
        expect(contract.reload).to be_active
      end

      it "leaves it pending when the card was removed since it was loaded" do
        contract.applied_rate_cards.load
        ContractRateCard.find(contract_rate_card.id).discard!

        expect(result).to be_success
        expect(contract.reload).to be_pending
      end
    end
  end

  context "when the billing schedule is locked" do
    before { allow(Customers::LockService).to receive(:call).and_raise(BaseLockService::FailedToAcquireLock) }

    it "returns a concurrency failure and leaves the contract pending" do
      expect(result.error).to be_a(BaseService::LockAcquisitionFailure)
      expect(contract.reload).to be_pending
      expect(BillingOperations::ScheduleJob).not_to have_been_enqueued
    end
  end

  context "with rate cards" do
    let(:queries) { [] }

    before { create(:contract_rate_card, organization:, contract:) }

    # Card and phase edits take the card lock, so holding it serializes them with activation.
    it "locks the cards while activating" do
      ActiveSupport::Notifications.subscribed(->(*, payload) { queries << payload[:sql] }, "sql.active_record") { result }

      expect(queries).to include(a_string_matching(/FROM "contract_rate_cards".*FOR UPDATE/m))
    end

    it "does not create an operation for an unpriced rate card" do
      expect { result }.not_to change(BillingOperation, :count)
    end
  end

  context "when the product catalog is disabled" do
    let(:organization) { create(:organization) }
    let(:product) { create(:product, :fixed, organization:) }
    let(:rate_card) { create(:rate_card, organization:, product:, billing_timing: "advance") }
    let(:contract_rate_card) do
      create(
        :contract_rate_card, organization:, contract:, rate_card:, units: 8,
        effective_date: started_at.to_date, billing_anchor_date: started_at.to_date
      )
    end

    before do
      contract_rate_card
      create(:rate_card_rate, organization:, rate_card:, effective_from: started_at, billing_interval_count: 1, billing_interval_unit: "month")
    end

    it "resets the clock and creates the initial operation" do
      expect { result }.to change(BillingOperation, :count).by(1)
      expect(contract_rate_card.reload.next_billing_at).to eq(started_at)
      expect(contract_rate_card.billing_operations.sole.segments.map(&:units)).to eq([8])
      expect(contract_rate_card.billing_operations.sole).to have_attributes(
        action_type: "renew_fixed_advance", reason: "contract_activation",
        billing_at: started_at, target_cycle_started_at: started_at
      )
    end
  end

  context "with event-only usage" do
    let(:billable_metric) do
      create(:billable_metric, organization:, aggregation_type: :sum_agg, recurring: false, field_name: "units")
    end
    let(:product) { create(:product, organization:, billable_metric:) }
    let(:rate_card) { create(:rate_card, organization:, product:, billing_timing: "advance") }
    let(:contract_rate_card) do
      create(
        :contract_rate_card, organization:, contract:, rate_card:,
        effective_date: started_at.to_date, billing_anchor_date: started_at.to_date
      )
    end

    before do
      contract_rate_card
      create(:rate_card_rate, organization:, rate_card:, effective_from: started_at, billing_interval_count: 1, billing_interval_unit: "month")
    end

    it "does not create a periodic operation and clears the billing date" do
      expect(contract_rate_card.periodic_billing_action).to be_nil
      expect { result }.not_to change(BillingOperation, :count)
      expect(contract_rate_card.reload.next_billing_at).to be_nil
    end
  end

  context "with a priced rate card" do
    let(:product) { create(:product, :fixed, organization:) }
    let(:rate_card) { create(:rate_card, organization:, product:, billing_timing: "arrears") }
    let(:rate_effective_from) { started_at }
    let(:contract_rate_card) do
      create(
        :contract_rate_card, organization:, contract:, rate_card:,
        effective_date: started_at.to_date, billing_anchor_date: started_at.to_date
      )
    end

    before do
      contract_rate_card
      create(:rate_card_rate, organization:, rate_card:, effective_from: rate_effective_from, billing_interval_count: 1, billing_interval_unit: "month")
    end

    it "sets the future close date without creating an operation" do
      expect { result }.not_to change(BillingOperation, :count)
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 10, 30))
      expect(BillingOperations::ScheduleJob).not_to have_been_enqueued
    end

    it "builds one schedule for resetting the cursor" do
      allow(Billing::RateCards::BuildScheduleService).to receive(:call).and_call_original

      result

      expect(Billing::RateCards::BuildScheduleService).to have_received(:call).once
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 10, 30))
    end

    context "with a second priced card" do
      let(:other_rate) { create(:rate_card_rate, organization:, rate_card: create(:rate_card, organization:, product:, billing_timing: "arrears"), effective_from: started_at) }
      let(:other_card) do
        create(:contract_rate_card, organization:, contract:, rate_card: other_rate.rate_card,
          effective_date: started_at.to_date, billing_anchor_date: started_at.to_date)
      end

      before { other_card }

      it "plans both cards with one pending and one completed history lookup" do
        queries = capture_sql { expect(result).to be_success }.grep(/SELECT DISTINCT ON .*FROM "billing_operations"/)
        expect(queries.grep(/"processed_at" IS NULL/).size).to eq(1)
        expect(queries.grep(/"processed_at" IS NOT NULL/).size).to eq(1)
        expect([contract_rate_card, other_card].map { it.reload.next_billing_at }).to eq([started_at + 1.month] * 2)
      end
    end

    context "when a rate card has no rates" do
      let(:failed_product) { create(:product, :fixed, organization:) }
      let(:failed_rate_card) { create(:rate_card, organization:, product: failed_product, billing_timing: "advance") }
      let(:failed_card) do
        create(
          :contract_rate_card, organization:, contract:, rate_card: failed_rate_card,
          effective_date: started_at.to_date, billing_anchor_date: started_at.to_date,
          next_billing_at: Time.utc(2026, 11, 30)
        )
      end

      before { failed_card }

      it "skips the card while activating and scheduling other cards" do
        expect(result).to be_success
        expect(contract.reload).to be_active
        expect(failed_card.reload.next_billing_at).to be_nil
        expect(failed_card.billing_operations).to be_empty
        expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 10, 30))
      end
    end

    context "when the contract starts at midday" do
      let(:started_at) { Time.zone.parse("2026-09-30T12:00:00Z") }

      it "plans from the start of the effective day" do
        result

        expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 10, 30))
      end
    end

    context "when the first rate starts after the contract" do
      let(:rate_effective_from) { started_at + 15.days }

      it "targets the first priced cycle and its billing date" do
        result

        expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 10, 30))
      end
    end

    it "does not reset the cursor when activation is retried" do
      result
      contract_rate_card.update!(next_billing_at: Time.utc(2026, 11, 30))

      expect(described_class.call(contract:, timestamp:)).to be_success
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 11, 30))
      expect(contract_rate_card.billing_operations).to be_empty
    end

    context "when the card bills in advance" do
      let(:rate_card) { create(:rate_card, organization:, product:, billing_timing: "advance") }

      it "persists an operation for the current cycle at activation" do
        expect { result }.to have_enqueued_job_after_commit(BillingOperations::ScheduleJob).with(customer.id)

        expect(contract_rate_card.billing_operations.sole).to have_attributes(
          action_type: "renew_fixed_advance", reason: "contract_activation",
          billing_at: started_at, target_cycle_started_at: started_at
        )
      end

      context "when several cycles have started since the start" do
        let(:timestamp) { Time.utc(2026, 12, 7, 10) }

        around { |example| travel_to(timestamp) { example.run } }

        def saved_operations
          contract_rate_card.billing_operations.order(:billing_at)
            .map { it.slice(:reason, :billing_at, :target_cycle_started_at).symbolize_keys }
        end

        it "saves only the initial operation and leaves the later cycles to the schedule job" do
          expect { result }.to have_enqueued_job_after_commit(BillingOperations::ScheduleJob).with(customer.id)

          expect(saved_operations).to eq([{reason: "contract_activation", billing_at: started_at, target_cycle_started_at: started_at}])
          expect(BillingOperations::ProcessJob).not_to have_been_enqueued
        end

        it "lets the schedule job save every due cycle up to the current one, once" do
          result
          perform_enqueued_jobs(only: BillingOperations::ScheduleJob)

          # Monthly advance cycles from Sep 30: the Nov 30 cycle contains Dec 7, so it is already due.
          expect(saved_operations).to eq([
            {reason: "contract_activation", billing_at: started_at, target_cycle_started_at: started_at},
            {reason: "periodic_continuation", billing_at: Time.utc(2026, 10, 30), target_cycle_started_at: Time.utc(2026, 10, 30)},
            {reason: "periodic_continuation", billing_at: Time.utc(2026, 11, 30), target_cycle_started_at: Time.utc(2026, 11, 30)}
          ])
          expect(BillingOperations::ProcessJob).to have_been_enqueued.with(customer.id)

          expect { BillingOperations::ScheduleJob.perform_now(customer.id) }.not_to change(BillingOperation, :count)
        end

        context "with a yearly arrears card whose first cycle has not closed" do
          let(:yearly_rate_card) { create(:rate_card, organization:, product:, billing_timing: "arrears") }
          let(:yearly_card) do
            create(
              :contract_rate_card, organization:, contract:, rate_card: yearly_rate_card,
              effective_date: started_at.to_date, billing_anchor_date: started_at.to_date
            )
          end

          before do
            yearly_card
            create(:rate_card_rate, organization:, rate_card: yearly_rate_card, effective_from: started_at, billing_interval_count: 1, billing_interval_unit: "year")
          end

          context "when activating exactly at the start of a later cycle" do
            let(:timestamp) { Time.utc(2026, 11, 30) }

            it "lets the schedule job save the cycle starting at that instant" do
              result
              perform_enqueued_jobs(only: BillingOperations::ScheduleJob)

              expect(saved_operations.map { it[:billing_at] }).to eq([started_at, Time.utc(2026, 10, 30), Time.utc(2026, 11, 30)])
              expect(yearly_card.billing_operations).to be_empty
              expect(yearly_card.reload.next_billing_at).to eq(Time.utc(2027, 9, 30))
            end
          end

          context "when activating one second before the start of a later cycle" do
            let(:timestamp) { Time.utc(2026, 11, 30) - 1.second }

            it "lets the schedule job save only the cycles already started" do
              result
              perform_enqueued_jobs(only: BillingOperations::ScheduleJob)

              expect(saved_operations.map { it[:billing_at] }).to eq([started_at, Time.utc(2026, 10, 30)])
              expect(yearly_card.billing_operations).to be_empty
              expect(yearly_card.reload.next_billing_at).to eq(Time.utc(2027, 9, 30))
            end
          end
        end
      end
    end

    context "when paid fees are regrouped after their service" do
      let(:billable_metric) do
        create(:billable_metric, organization:, aggregation_type: :sum_agg, recurring: false, field_name: "units")
      end
      let(:product) { create(:product, organization:, billable_metric:) }
      let(:rate_card) do
        create(:rate_card, organization:, product:, billing_timing: "advance", regroup_paid_fees: "invoice", display_on_invoice: false)
      end

      it "sets the regrouping date to the end of the first service segment" do
        result

        expect(contract_rate_card.billing_operations).to be_empty
        expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 10, 30))
      end
    end

    context "when operation persistence fails" do
      let(:timestamp) { Time.utc(2026, 10, 30) }

      before do
        contract_rate_card
        allow(BillingOperation).to receive(:new).and_wrap_original do |original, *args, **kwargs, &block|
          operation = original.call(*args, **kwargs, &block)
          if operation.contract_rate_card_id == contract_rate_card.id
            operation.errors.add(:billing_at, :invalid)
            allow(operation).to receive(:save!).and_raise(ActiveRecord::RecordInvalid.new(operation))
          end
          operation
        end
      end

      it "rolls back the activation, cursor and notifications" do
        previous_cursor = contract_rate_card.reload.next_billing_at
        expect { result }.not_to have_enqueued_job(SendWebhookJob)

        expect(result).not_to be_success
        expect(contract.reload).to be_pending
        expect(contract_rate_card.reload.next_billing_at).to eq(previous_cursor)
        expect(contract_rate_card.billing_operations).to be_empty
        expect(BillingOperations::ScheduleJob).not_to have_been_enqueued
      end
    end

    context "when cursor persistence fails after an earlier card was seeded" do
      let(:failure_product) { create(:product, :fixed, organization:) }
      let(:failure_rate_card) { create(:rate_card, organization:, product: failure_product, billing_timing: "advance") }
      let(:failure_card) do
        create(
          :contract_rate_card, organization:, contract:, rate_card: failure_rate_card,
          effective_date: started_at.to_date, billing_anchor_date: started_at.to_date
        )
      end
      let(:operation_writes) { [] }

      before do
        failure_card
        create(:rate_card_rate, organization:, rate_card: failure_rate_card, effective_from: started_at, billing_interval_count: 1, billing_interval_unit: "month")
        allow(ContractRateCards::ResetBillingClockService).to receive(:call!).and_wrap_original do |original, **attributes|
          operation_writes << attributes
          if operation_writes.size == 2
            failure_card.errors.add(:next_billing_at, :invalid)
            failure = BaseService::Result.new.record_validation_failure!(record: failure_card)
            raise BaseService::FailedResult.new(failure, "cursor failed")
          end

          original.call(**attributes)
        end
      end

      it "rolls back activation, cursors and started notifications" do
        expect { result }
          .to not_have_enqueued_job(SendWebhookJob)
          .and not_change { [contract_rate_card.reload.next_billing_at, failure_card.reload.next_billing_at] }
        expect(BillingOperations::ScheduleJob).not_to have_been_enqueued
        expect(result).not_to be_success
        expect(contract.reload).to be_pending
        expect(BillingOperation.where(contract_rate_card_id: [contract_rate_card.id, failure_card.id])).to be_empty
      end
    end
  end

  context "with cards still starting on a previous start date" do
    let(:inherited_card) do
      create(
        :contract_rate_card,
        organization:,
        contract:,
        effective_date: Date.new(2026, 9, 15),
        billing_anchor_date: Date.new(2026, 9, 15)
      )
    end
    let(:anchored_card) do
      create(
        :contract_rate_card,
        organization:,
        contract:,
        effective_date: Date.new(2026, 9, 15),
        billing_anchor_date: Date.new(2026, 10, 1)
      )
    end
    let(:current_card) do
      create(
        :contract_rate_card,
        organization:,
        contract:,
        effective_date: Date.new(2026, 9, 30),
        billing_anchor_date: Date.new(2026, 9, 20)
      )
    end

    let(:dated_card) do
      create(:contract_rate_card, organization:, contract:, billing_timezone: "UTC", effective_date: Date.new(2026, 10, 15), billing_anchor_date: Date.new(2026, 9, 30))
    end

    before do
      inherited_card
      anchored_card
      current_card
      dated_card
    end

    it "starts them with the contract, keeping an anchor set on a card" do
      result

      expect(inherited_card.reload).to have_attributes(effective_date: Date.new(2026, 9, 30), billing_anchor_date: Date.new(2026, 9, 30))
      expect(anchored_card.reload).to have_attributes(effective_date: Date.new(2026, 9, 30), billing_anchor_date: Date.new(2026, 10, 1))
    end

    it "leaves a card already starting with the contract as it is" do
      result

      expect(current_card.reload).to have_attributes(effective_date: Date.new(2026, 9, 30), billing_anchor_date: Date.new(2026, 9, 20))
    end

    it "keeps the date of a card starting after the contract" do
      result

      expect(dated_card.reload.effective_date).to eq(Date.new(2026, 10, 15))
    end

    context "when the stale cards are priced" do
      let(:stale_cards) { [inherited_card, anchored_card] }

      before do
        stale_cards.each do |card|
          create(:rate_card_rate, organization:, rate_card: card.rate_card, effective_from: started_at)
          create(:contract_rate_card_term, organization:, contract_rate_card: card, effective_date: card.effective_date)
        end
        allow(Billing::RateCards::Schedule).to receive(:new).and_call_original
        allow(ContractRateCards::ResetBillingClockService).to receive(:call!).and_call_original
      end

      it "reseeds the initial terms and initializes each schedule only once" do
        expect(result).to be_success

        expect(Billing::RateCards::Schedule).to have_received(:new).exactly(2).times
        stale_cards.each do |card|
          expect(ContractRateCards::ResetBillingClockService).to have_received(:call!)
            .with(hash_including(contract_rate_card: card)).once
          expect(card.terms.sole.effective_date).to eq(started_at.to_date)
        end
      end
    end
  end

  context "when the customer moved timezone after the card was captured" do
    let(:customer) { create(:customer, organization:, timezone: "America/New_York") }
    let(:started_at) { Time.zone.parse("2026-03-01T00:00:00Z") }
    let(:billing_timezone) { "UTC" }
    let(:contract_rate_card) do
      create(
        :contract_rate_card,
        organization:,
        contract:,
        billing_timezone:,
        effective_date: Date.new(2026, 3, 1),
        billing_anchor_date: Date.new(2026, 3, 1)
      )
    end

    before do
      contract_rate_card
      allow(ContractRateCards::SeedLifecycleService).to receive(:call!).and_call_original
    end

    it "does not reseed a card whose start day matches in its own timezone" do
      expect(result).to be_success
      expect(ContractRateCards::SeedLifecycleService).not_to have_received(:call!)
      expect(contract_rate_card.reload).to have_attributes(
        billing_timezone: "UTC",
        effective_date: Date.new(2026, 3, 1),
        billing_anchor_date: Date.new(2026, 3, 1)
      )
    end

    context "with a stale card" do
      let(:contract_rate_card) do
        create(
          :contract_rate_card,
          organization:,
          contract:,
          billing_timezone:,
          effective_date: Date.new(2026, 2, 15),
          billing_anchor_date: Date.new(2026, 2, 15)
        )
      end

      it "reseeds it in its own timezone" do
        expect(result).to be_success
        expect(contract_rate_card.reload).to have_attributes(
          billing_timezone: "UTC",
          effective_date: Date.new(2026, 3, 1),
          billing_anchor_date: Date.new(2026, 3, 1)
        )
      end
    end

    context "with a legacy card without a timezone" do
      let(:billing_timezone) { nil }

      it "reseeds it in the customer's current timezone and leaves the timezone empty" do
        expect(result).to be_success
        # 2026-03-01T00:00Z is 2026-02-28 19:00 in New York
        expect(contract_rate_card.reload).to have_attributes(
          billing_timezone: nil,
          effective_date: Date.new(2026, 2, 28),
          billing_anchor_date: Date.new(2026, 2, 28)
        )
      end
    end
  end

  context "with a card whose cadence changed while the contract was pending" do
    let(:rate_card) { create(:rate_card, organization:) }
    let(:timestamp) { Time.current }
    # The target cycle is resolved again from the current cadence at activation.
    let(:contract_rate_card) do
      create(
        :contract_rate_card,
        organization:,
        contract:,
        rate_card:,
        effective_date: Date.new(2026, 9, 30),
        billing_anchor_date: Date.new(2026, 9, 30)
      )
    end

    around { |example| travel_to(Time.zone.parse("2026-10-20T10:00:00Z")) { example.run } }

    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2026-09-01"), billing_interval_unit: "week")
      create(:rate_phase, :contract_level, organization:, contract_rate_card:)
    end

    # The first weekly period remains anchored to the card's original effective date.
    it "resolves the original target cycle from the current cadence" do
      result

      expect(contract_rate_card.reload.next_billing_at).to eq(Time.zone.parse("2026-10-07"))
      expect(contract_rate_card.billing_operations.sole).to have_attributes(
        action_type: "close_metered_arrears", reason: "contract_activation",
        billing_at: Time.zone.parse("2026-10-07"), target_cycle_started_at: Time.zone.parse("2026-09-30")
      )
    end
  end

  context "with a contract wallet credit allocation" do
    let(:customer) { create(:customer, organization:, timezone: "UTC") }
    let(:started_at) { Time.utc(2026, 1, 1) }
    let(:timestamp) { Time.utc(2026, 3, 15) }
    let(:product) { create(:product, :fixed, organization:) }
    let(:rate_card) { create(:rate_card, organization:, product:, billing_timing: "arrears") }
    let(:contract_rate_card) do
      create(
        :contract_rate_card, organization:, contract:, rate_card:,
        effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1)
      )
    end
    let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
    let(:credit_allocation) { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, product:) }

    before do
      contract_rate_card
      create(:rate_card_rate, organization:, rate_card:, effective_from: started_at, billing_interval_count: 1, billing_interval_unit: "month")
      credit_allocation
    end

    it "activates the contract without a grant date" do
      expect { result }.not_to have_enqueued_job(CatalogWallets::SettleDueGrantsJob)
      expect(result).to be_success
      expect(contract.reload).to be_active
      expect(contract_rate_card.billing_operations.sole).to have_attributes(reason: "contract_activation")
      expect(credit_allocation.reload.next_grant_at).to be_nil
    end

    context "when catalog wallets are enabled" do
      let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }

      it "sets the first cycle start as the grant date" do
        expect(result).to be_success
        expect(contract.reload).to be_active
        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 1, 1))
      end

      context "when a wallet has two credit allocations due" do
        let(:other_credit_allocation) { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, product:) }

        before { other_credit_allocation }

        it "enqueues one grant settlement for the wallet" do
          expect { result }.to have_enqueued_job_after_commit(CatalogWallets::SettleDueGrantsJob).with(catalog_wallet.id).exactly(:once)
          expect(other_credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 1, 1))
        end
      end

      context "when a wallet's first grant falls after the activation" do
        let(:timestamp) { Time.utc(2026, 4, 1) - 1.second }
        let(:later_product) { create(:product, :fixed, organization:) }
        let(:later_rate_card) { create(:rate_card, organization:, product: later_product, billing_timing: "arrears") }
        let(:later_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
        let(:later_credit_allocation) do
          create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: later_wallet, product: later_product)
        end

        before do
          create(
            :contract_rate_card, organization:, contract:, rate_card: later_rate_card,
            effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1)
          )
          create(
            :rate_card_rate, organization:, rate_card: later_rate_card, effective_from: Time.utc(2026, 4, 1),
            billing_interval_count: 1, billing_interval_unit: "month"
          )
          later_credit_allocation
        end

        it "dates the grant without a settlement for that wallet" do
          expect(result).to be_success
          expect(later_credit_allocation.reload.next_grant_at).to eq(timestamp + 1.second)
          expect(CatalogWallets::SettleDueGrantsJob).not_to have_been_enqueued.with(later_wallet.id)
          expect(CatalogWallets::SettleDueGrantsJob).to have_been_enqueued.with(catalog_wallet.id)
        end
      end

      context "when recomputing a credit allocation fails" do
        let(:failure) { BaseService::Result.new.single_validation_failure!(field: :base, error_code: "cannot_schedule") }

        before do
          allow(CatalogWalletCreditAllocations::RecomputeNextGrantAtService).to receive(:call!)
            .and_raise(failure.error)
        end

        it "rolls the activation back" do
          expect { result }.not_to have_enqueued_job(CatalogWallets::SettleDueGrantsJob)
          expect(result).to be_failure
          expect(contract.reload).to be_pending
          expect(contract_rate_card.billing_operations).to be_empty
        end
      end

      context "when the contract activates on its start" do
        let(:timestamp) { started_at }

        it "enqueues a grant settlement without a billing run" do
          expect { result }.to have_enqueued_job_after_commit(CatalogWallets::SettleDueGrantsJob).with(catalog_wallet.id)
          expect(BillingOperations::ProcessJob).not_to have_been_enqueued
          expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 1, 1))
        end
      end

      context "when the start has not arrived yet" do
        let(:timestamp) { started_at - 1.second }

        it "keeps the credit allocation without a grant date" do
          expect { result }.not_to have_enqueued_job(CatalogWallets::SettleDueGrantsJob)
          expect(contract.reload).to be_pending
          expect(credit_allocation.reload.next_grant_at).to be_nil
        end
      end
    end
  end

  context "when the external id was billed past the start" do
    let(:timestamp) { Time.zone.parse("2026-10-20T15:00:00Z") }
    let(:ended_at) { Time.zone.parse("2026-10-20T14:00:00.1234Z") }
    let(:previous_attributes) { {organization:, customer:, external_id: contract.external_id, started_at: started_at - 1.month} }
    let(:previous_contract) { create(:contract, :terminated, **previous_attributes, terminated_at: ended_at) }
    let(:contract_rate_card) do
      create(:contract_rate_card, organization:, contract:, effective_date: started_at.to_date, billing_anchor_date: started_at.to_date)
    end

    let(:previous_card) { create(:contract_rate_card, organization:, contract: previous_contract) }

    def create_operation(card = previous_card, to: ended_at, status: :finalized, action_type: "close_metered_arrears")
      create(
        :billing_operation, organization:, customer:, contract_rate_card: card, action_type:,
        invoice: create(:invoice, organization:, customer:, status:), coverage_started_at: previous_contract.started_at, coverage_ended_at: to
      )
    end

    it "starts the contract when the previous one ended and keeps its billing anchor" do
      create_operation
      contract_rate_card

      expect(result).to be_success
      expect(contract.reload).to have_attributes(
        started_at: Time.zone.parse("2026-10-20T14:00:00.124Z"), billing_anchor_date: Date.new(2026, 9, 30)
      )
      expect(contract_rate_card.reload).to have_attributes(
        effective_date: Date.new(2026, 10, 20), billing_anchor_date: Date.new(2026, 9, 30)
      )
    end

    it "starts the contract at the planned end of the previous one when it was terminated later" do
      previous_contract.update!(ended_at: Time.zone.parse("2026-10-20T13:00:00Z"))
      create_operation(to: previous_contract.ended_at)

      result

      expect(contract.reload.started_at).to eq(Time.zone.parse("2026-10-20T13:00:00Z"))
    end

    it "keeps the start when the final invoice of the previous contract was deleted" do
      create_operation(status: :deleted)

      result

      expect(contract.reload).to have_attributes(started_at:, billing_anchor_date: nil)
    end

    it "keeps the start when the previous contract billed nothing" do
      previous_card

      result

      expect(contract.reload.started_at).to eq(started_at)
    end

    it "starts the contract when the previous one ended if it only billed usage in advance" do
      create(
        :product_fee, organization:, contract: previous_contract, contract_rate_card: previous_card, subscription: nil, pay_in_advance: true,
        invoice: create(:invoice, organization:, customer:)
      )

      result

      expect(contract.reload.started_at).to eq(Time.zone.parse("2026-10-20T14:00:00.124Z"))
    end

    context "when the final invoice of one card was deleted" do
      let(:other_card) { create(:contract_rate_card, organization:, contract: previous_contract) }
      let(:billed_until) { Time.zone.parse("2026-10-10T00:00:00Z") }

      before { create_operation(status: :deleted) }

      it "starts the contract at the end of the usage billed before it" do
        create_operation(to: billed_until)

        result

        expect(contract.reload.started_at).to eq(billed_until)
      end

      it "starts the contract when the previous one ended if another card billed its usage until then" do
        create_operation(other_card)

        result

        expect(contract.reload.started_at).to eq(Time.zone.parse("2026-10-20T14:00:00.124Z"))
      end

      it "ignores the coverage of a card billed in advance" do
        create_operation(to: billed_until)
        create_operation(other_card, to: ended_at + 10.days, action_type: "renew_fixed_advance")

        result

        expect(contract.reload.started_at).to eq(billed_until)
      end
    end

    context "when only the invoice of a card billed in advance was deleted" do
      before { create_operation(to: ended_at + 10.days, status: :deleted, action_type: "renew_fixed_advance") }

      it "starts the contract when the previous one ended if its usage is still billed" do
        create_operation(create(:contract_rate_card, organization:, contract: previous_contract))

        result

        expect(contract.reload.started_at).to eq(Time.zone.parse("2026-10-20T14:00:00.124Z"))
      end

      it "keeps the start if nothing else was billed" do
        result

        expect(contract.reload.started_at).to eq(started_at)
      end
    end

    it "keeps the start when the previous contract closed without an invoice" do
      create_operation.update!(invoice: nil, processed_at: ended_at)

      result

      expect(contract.reload.started_at).to eq(started_at)
    end

    it "starts the contract when the previous one ended while its final invoice is pending" do
      create_operation.update!(invoice: nil)

      result

      expect(contract.reload.started_at).to eq(Time.zone.parse("2026-10-20T14:00:00.124Z"))
    end

    it "starts the contract after the latest of a previous contract and a previous subscription" do
      create_operation
      create(:subscription, :terminated, organization:, customer:, external_id: contract.external_id, terminated_at: ended_at - 10.days)

      result

      expect(contract.reload.started_at).to eq(Time.zone.parse("2026-10-20T14:00:00.124Z"))
    end

    it "starts the contract after the subscription when only the later contract's invoice was deleted" do
      create_operation(status: :deleted)
      create(
        :subscription, :terminated, organization:, customer:, external_id: contract.external_id,
        terminated_at: Time.zone.parse("2026-10-10T14:00:00Z")
      )

      result

      expect(contract.reload.started_at).to eq(Time.zone.parse("2026-10-10T14:00:00.001Z"))
    end

    it "reads the billed coverage of every previous contract in one query" do
      create_list(:contract, 3, :terminated, **previous_attributes, terminated_at: ended_at).each do |previous|
        create(:billing_operation, organization:, customer:, contract_rate_card: create(:contract_rate_card, organization:, contract: previous))
      end
      coverage_queries = []
      counter = ->(*, payload) { coverage_queries << payload[:sql] if payload[:sql].match?(/FROM "billing_operations".*GROUP BY/m) }

      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { result }

      expect(coverage_queries.size).to eq(1)
      expect(contract.reload.started_at).to eq(Time.zone.parse("2026-10-20T14:00:00.124Z"))
    end

    context "when the previous contract ended within the millisecond of the start" do
      let(:started_at) { Time.zone.parse("2026-10-20T14:00:00.123789Z") }

      it "starts the contract at the next millisecond" do
        create_operation

        result

        expect(contract.reload.started_at).to eq(Time.zone.parse("2026-10-20T14:00:00.124Z"))
      end
    end

    context "when the previous one ended on the millisecond of the start" do
      let(:started_at) { Time.zone.parse("2026-10-20T14:00:00.123Z") }
      let(:ended_at) { started_at }

      it "keeps the start after a contract" do
        create_operation

        result

        expect(contract.reload.started_at).to eq(started_at)
      end

      it "starts the contract at the next millisecond after a subscription" do
        create(:subscription, :terminated, organization:, customer:, external_id: contract.external_id, terminated_at: ended_at)

        result

        expect(contract.reload.started_at).to eq(Time.zone.parse("2026-10-20T14:00:00.124Z"))
      end
    end

    it "ignores the contracts of another external id or organization" do
      create(:contract, :terminated, **previous_attributes, external_id: "other", terminated_at: ended_at)
      create(:contract, :terminated, external_id: contract.external_id, terminated_at: ended_at)

      result

      expect(contract.reload.started_at).to eq(started_at)
    end

    it "starts the contract when the previous subscription ended" do
      create(:subscription, :terminated, organization:, customer:, external_id: contract.external_id, terminated_at: ended_at)

      result

      expect(contract.reload.started_at).to eq(Time.zone.parse("2026-10-20T14:00:00.124Z"))
    end

    it "keeps the start when the previous subscription ended without an invoice" do
      create(
        :subscription, :terminated, organization:, customer:, external_id: contract.external_id,
        terminated_at: ended_at, on_termination_invoice: :skip
      )

      result

      expect(contract.reload.started_at).to eq(started_at)
    end
  end

  context "when the start has not arrived yet" do
    let(:timestamp) { started_at - 1.second }

    it "keeps the contract pending" do
      expect { result }.not_to have_enqueued_job(SendWebhookJob)
      expect(result).to be_success
      expect(contract.reload).to be_pending
      expect(BillingOperations::ScheduleJob).not_to have_been_enqueued
      expect(Utils::ActivityLog).not_to have_produced("contract.started").after_commit
    end
  end

  context "when the customer was deleted since the activation was enqueued" do
    before { customer.discard! }

    it "keeps the contract pending without scheduling billing" do
      expect { result }.not_to have_enqueued_job(SendWebhookJob)
      expect(result).to be_success
      expect(contract.reload).to be_pending
      expect(BillingOperations::ScheduleJob).not_to have_been_enqueued
      expect(Utils::ActivityLog).not_to have_produced("contract.started").after_commit
    end
  end

  context "when the contract was canceled since it was loaded" do
    before { Contract.where(id: contract.id).update_all(status: :canceled) } # rubocop:disable Rails/SkipsModelValidations

    it "leaves it canceled" do
      expect { result }.not_to have_enqueued_job(SendWebhookJob)
      expect(result).to be_success
      expect(contract.reload).to be_canceled
      expect(BillingOperations::ScheduleJob).not_to have_been_enqueued
      expect(Utils::ActivityLog).not_to have_produced("contract.started").after_commit
    end
  end

  context "when an active contract shares its external id" do
    before { create(:contract, organization:, customer:, external_id: contract.external_id) }

    it "fails instead of leaving the replacement waiting unnoticed" do
      expect { result }.not_to have_enqueued_job(SendWebhookJob)
      expect(result).not_to be_success
      expect(result.error.messages[:external_id]).to eq(["active_contract_exists"])
      expect(contract.reload).to be_pending
      expect(BillingOperations::ScheduleJob).not_to have_been_enqueued
      expect(Utils::ActivityLog).not_to have_produced("contract.started").after_commit
    end
  end

  context "when the contract is missing" do
    let(:contract) { nil }

    it "returns a not found failure" do
      expect(result.error).to be_a(BaseService::NotFoundFailure)
    end
  end
end
