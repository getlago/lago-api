# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingOperations::ProcessJob, job: true do
  subject(:perform_job) { described_class.perform_now(customer.id) }

  let(:organization) { create(:organization, webhook_url: nil) }
  let(:customer) { create(:customer, organization:, timezone: "UTC") }
  let(:started_at) { Time.utc(2026, 1, 1) }
  let(:timestamp) { Time.utc(2026, 4, 1) }
  let(:contract) { create(:contract, organization:, customer:, started_at:) }
  let(:product) { create(:product, :fixed, organization:) }
  let(:rate_card) { create(:rate_card, organization:, product:, billing_timing: "arrears", currency: "USD", proration: true) }
  let(:effective_from) { started_at }
  let(:initial_rate) { create(:rate_card_rate, organization:, rate_card:, effective_from:, rate_properties: {"amount" => "31"}) }
  let(:contract_rate_card) do
    create(:contract_rate_card, organization:, contract:, rate_card:, units: 1,
      effective_date: started_at.to_date, billing_anchor_date: started_at.to_date, next_billing_at: Time.utc(2026, 2, 1))
  end
  let(:schedule) { Billing::RateCards::BuildScheduleService.call!(contract_rate_card:).schedule }
  let(:operations) do
    (1..3).map do |month|
      cycle_started_at = Time.utc(2026, month, 1)
      obligations = schedule.obligations_for_cycle(cycle_started_at)
      if obligations.empty?
        create(:billing_operation, organization:, customer:, contract_rate_card:,
          action_type: "close_fixed_arrears", billing_at: Time.utc(2026, month + 1, 1),
          target_cycle_started_at: cycle_started_at)
      else
        planned_operation = BillingOperations::Schedule::PlannedOperation.from_obligation(obligations.sole)
        BillingOperations::CreateService.call!(
          contract_rate_card:, action_type: "close_fixed_arrears", reason: :periodic_continuation, planned_operation:
        ).operation
      end
    end
  end

  around { |example| travel_to(timestamp) { example.run } }

  before do
    initial_rate
    operations
  end

  it_behaves_like "a unique job" do
    let(:job_args) { [customer.id] }

    before { described_class.unlock! }
    after { described_class.unlock! }

    it "does not let a queued recovery prevent regular billing for the same customer" do
      described_class.perform_later(customer.id, recovery_only: true)

      expect { described_class.perform_later(customer.id) }.to have_enqueued_job(described_class).with(customer.id).once
      expect { described_class.perform_later(customer.id, recovery_only: true) }.not_to have_enqueued_job(described_class)
    end
  end

  it "queues one continuation and drains the backlog without another clock tick" do
    expect { perform_job }.to have_enqueued_job(described_class).with(customer.id).once
    expect(operations.map { it.reload.processed_at }).to eq([timestamp, nil, nil])

    perform_all_enqueued_jobs(only: [described_class])

    expect(operations.map { it.reload.processed_at }).to eq([timestamp, timestamp, timestamp])
    expect(operations.map { it.invoice.total_amount_cents }).to eq([3100, 3100, 3100])
    expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 5, 1))
    expect(enqueued_jobs(only: [described_class])).to be_empty

    expect { described_class.perform_now(customer.id) }.not_to change { customer.invoices.count }
    expect(enqueued_jobs(only: [described_class])).to be_empty
  end

  context "with two workers processing the same due customer", transaction: false do
    let(:timestamp) { Time.utc(2026, 2, 1) }
    let(:contract) { create(:contract, organization:, customer:, started_at:, consolidate_invoice: true) }
    let(:revised_rate) do
      create(:rate_card_rate, organization:, rate_card:, effective_from: started_at + 1.day, rate_properties: {"amount" => "62"})
    end
    let(:other_rate) do
      card = create(:rate_card, organization:, product:, billing_timing: "arrears", currency: "USD", proration: true)
      create(:rate_card_rate, organization:, rate_card: card, effective_from: started_at, rate_properties: {"amount" => "31"})
    end
    let(:other_card) do
      create(:contract_rate_card, organization:, contract:, rate_card: other_rate.rate_card, units: 1,
        effective_date: started_at.to_date, billing_anchor_date: started_at.to_date, next_billing_at: timestamp)
    end
    let(:operations) do
      revised_rate
      contract_rate_card
      other_card
      BillingOperations::ScheduleService.call!(customer:, timestamp:).billing_operations
    end

    it "completes both operations and writes each fee once even after a retry" do
      expect(customer.billing_operations.pending.count).to eq(2)
      process_in_two_workers

      invoice = customer.invoices.sole
      # First card: $31 * 1/31 + $62 * 30/31. Second card: $31 for all of January.
      expect(invoice).to have_attributes(status: "finalized", total_amount_cents: 9_200)
      expect(organization.fees.where(contract:).pluck(:contract_rate_card_id, :rate_card_rate_id, :invoice_id, :amount_cents)).to match_array([
        [contract_rate_card.id, initial_rate.id, invoice.id, 100],
        [contract_rate_card.id, revised_rate.id, invoice.id, 6_000],
        [other_card.id, other_rate.id, invoice.id, 3_100]
      ])
      expect(customer.billing_operations.pluck(:id, :invoice_id, :processed_at)).to match_array(
        operations.map { |operation| [operation.id, invoice.id, timestamp] }
      )
      expect([contract_rate_card, other_card].map { |card| card.reload.next_billing_at }).to eq([Time.utc(2026, 3, 1)] * 2)
      expect(enqueued_jobs(only: [described_class])).to be_empty

      expect { perform_job }.not_to change {
        [
          customer.invoices.order(:id).pluck(:id, :total_amount_cents),
          invoice.fees.order(:id).pluck(:id, :amount_cents),
          customer.billing_operations.order(:id).pluck(:id, :processed_at, :invoice_id)
        ]
      }
      expect(enqueued_jobs(only: [described_class])).to be_empty
    end

    def process_in_two_workers
      customer_id = customer.id
      job_class = described_class
      ready = Queue.new
      start = Queue.new
      threads = Array.new(2) do
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do |connection|
            ready << connection.object_id
            start.pop
            job_class.perform_now(customer_id)
          end
        end
      end

      Timeout.timeout(15) do
        expect(Array.new(2) { ready.pop }.uniq.size).to eq(2)
        2.times { start << true }
        threads.each(&:value)
      end
    ensure
      threads&.each { |thread| thread.kill.join(1) if thread.alive? }
    end
  end

  context "when the first operation completes without an invoice" do
    let(:effective_from) { Time.utc(2026, 2, 15) }

    it "continues after empty coverage rather than using invoice creation as progress" do
      expect { perform_job }.to have_enqueued_job(described_class).with(customer.id).once
      expect(operations.first.reload).to have_attributes(processed_at: timestamp, invoice_id: nil)
      expect(customer.invoices).to be_empty

      perform_all_enqueued_jobs(only: [described_class])

      expect(operations.map { it.reload.processed_at }).to eq([timestamp, timestamp, timestamp])
      expect(operations.drop(1).map { it.invoice.total_amount_cents }).to eq([1550, 3100]) # $31 * 14/28 days, then a full month.
      expect(enqueued_jobs(only: [described_class])).to be_empty
    end
  end

  context "when operations are not due" do
    let(:timestamp) { Time.utc(2026, 1, 31) }

    it "does not queue a continuation without progress" do
      expect { perform_job }.not_to have_enqueued_job(described_class)
      expect(operations.map { it.reload.processed_at }).to eq([nil, nil, nil])
    end
  end

  context "when only unsupported reconciliation remains" do
    let(:operations) do
      [create(:billing_operation, organization:, customer:, contract_rate_card:,
        action_type: "reconcile_advance_coverage", reason: "rate_change", billing_at: timestamp,
        target_cycle_started_at: started_at)]
    end

    it "does not repeatedly dispatch work the processor excludes" do
      expect { perform_job }.not_to have_enqueued_job(described_class)
      expect(operations.sole.reload.processed_at).to be_nil
    end
  end

  context "when the card is discarded" do
    before { contract_rate_card.discard! }

    it "does not queue a continuation for excluded work" do
      expect { perform_job }.not_to have_enqueued_job(described_class)
      expect(operations.map { it.reload.processed_at }).to eq([nil, nil, nil])
    end
  end

  context "when processing fails" do
    let(:failure) { BaseService::Result.new.single_validation_failure!(field: :base, error_code: "cannot_bill") }
    let(:failing_card) { contract_rate_card }

    before do
      allow(BillingOperations::ComputeInvoiceService).to receive(:call!).and_wrap_original do |original, **args|
        if args.fetch(:segments_by_operation).keys.any? { |operation| operation.contract_rate_card_id == failing_card.id }
          raise BaseService::FailedResult.new(failure, "cannot bill")
        end

        original.call(**args)
      end
    end

    it "leaves the failed operation pending without an immediate retry loop" do
      expect { perform_job }.to raise_error(BaseService::FailedResult)
      expect(enqueued_jobs(only: [described_class])).to be_empty
      expect(operations.map { it.reload.processed_at }).to eq([nil, nil, nil])
      expect(customer.invoices).to be_empty
    end

    context "when another card can progress in a separate invoice batch" do
      let(:failing_contract) { create(:contract, organization:, customer:, started_at:, consolidate_invoice: false) }
      let(:failing_card) do
        create(:contract_rate_card, organization:, contract: failing_contract, rate_card:, units: 1,
          effective_date: started_at.to_date, billing_anchor_date: started_at.to_date, next_billing_at: Time.utc(2026, 2, 1))
      end
      let(:failing_operations) do
        failing_schedule = Billing::RateCards::BuildScheduleService.call!(contract_rate_card: failing_card).schedule
        (1..2).map do |month|
          obligation = failing_schedule.obligations_for_cycle(Time.utc(2026, month, 1)).sole
          planned_operation = BillingOperations::Schedule::PlannedOperation.from_obligation(obligation)
          BillingOperations::CreateService.call!(
            contract_rate_card: failing_card, action_type: "close_fixed_arrears", reason: :periodic_continuation, planned_operation:
          ).operation
        end
      end

      before { failing_operations }

      it "reports the failure but continues billing the healthy card until no progress remains" do
        expect { perform_job }.to raise_error(BaseService::FailedResult, "cannot bill")
        expect(enqueued_jobs(only: [described_class]).size).to eq(1)
        expect(operations.map { it.reload.processed_at }).to eq([timestamp, nil, nil])

        operations.drop(1).each do |operation|
          expect { perform_enqueued_jobs(only: described_class) }.to raise_error(BaseService::FailedResult, "cannot bill")
          expect(enqueued_jobs(only: [described_class]).size).to eq(1)
          expect(operation.reload.processed_at).to eq(timestamp)
        end

        expect { perform_enqueued_jobs(only: described_class) }.to raise_error(BaseService::FailedResult, "cannot bill")
        expect(enqueued_jobs(only: [described_class])).to be_empty
        expect(contract_rate_card.fees.pluck(:amount_cents)).to match_array([3100, 3100, 3100])
        expect(customer.invoices.ids).to match_array(operations.map(&:invoice_id))
        expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 5, 1))
        expect(failing_card.billing_operations.pending).to match_array(failing_operations)
        expect(failing_operations.map { it.reload.invoice_id }).to eq([nil, nil])
        expect(failing_card.fees).to be_empty
        expect(failing_card.reload.next_billing_at).to eq(Time.utc(2026, 2, 1))
      end
    end
  end

  context "with a due contract wallet credit allocation" do
    let(:organization) { create(:organization, webhook_url: nil, feature_flags: %w[product_catalog catalog_wallets]) }
    let(:timestamp) { Time.utc(2026, 2, 1) }
    let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
    let(:credit_allocation) do
      create(:catalog_wallet_credit_allocation, catalog_wallet:, organization:, product:, credit_amount_cents: 10_000,
        next_grant_at: Time.utc(2026, 2, 1))
    end

    before { credit_allocation }

    it "leaves wallet grants and pending charges to regular billing during recovery" do
      described_class.perform_now(customer.id, recovery_only: true)

      expect(CatalogWalletTransaction.where(catalog_wallet:)).to be_empty
      expect(credit_allocation.reload.next_grant_at).to eq(timestamp)
      expect(operations.first.reload.processed_at).to be_nil
      expect(customer.invoices).to be_empty
      expect(enqueued_jobs(only: [described_class])).to be_empty
    end

    context "when the customer's wallet lock is held" do
      before { stub_const("Customers::LockService::ACQUIRE_LOCK_TIMEOUT", 0.seconds) }

      it "retries the billing run until the grant is settled" do
        with_advisory_lock("customer-#{customer.id}-catalog_wallet", lock_released_after: 2.seconds) do
          expect { perform_job }.to have_enqueued_job(described_class).with(customer.id)
        end

        expect(customer.invoices.count).to eq(0)
        expect(operations.first.reload.processed_at).to be_nil
        expect(CatalogWalletTransaction.where(catalog_wallet:)).to be_empty

        perform_enqueued_jobs(only: described_class)

        expect(CatalogWalletTransaction.where(catalog_wallet:, allocation_type: "billing_cycle").sole).to have_attributes(
          status: "settled", source_cycle_started_at: Time.utc(2026, 2, 1)
        )
        expect(customer.invoices.count).to eq(1)
        expect(operations.first.reload.processed_at).to eq(timestamp)

        expect { described_class.perform_now(customer.id) }.not_to change {
          [CatalogWalletTransaction.where(catalog_wallet:).count, customer.invoices.count]
        }
      end

      context "with an invoice grace period" do
        let(:customer) { create(:customer, organization:, timezone: "UTC", invoice_grace_period: 3) }

        it "retries the billing run after its draft invoice until the grant is settled" do
          with_advisory_lock("customer-#{customer.id}-catalog_wallet", lock_released_after: 2.seconds) do
            expect { perform_job }.to have_enqueued_job(described_class).with(customer.id)
          end

          expect(customer.invoices.sole).to be_draft
          expect(operations.first.reload.processed_at).to eq(timestamp)
          expect(CatalogWalletTransaction.where(catalog_wallet:)).to be_empty

          perform_enqueued_jobs(only: described_class)

          expect(CatalogWalletTransaction.where(catalog_wallet:, allocation_type: "billing_cycle").sole).to have_attributes(
            status: "settled", source_cycle_started_at: Time.utc(2026, 2, 1)
          )
          expect(customer.invoices.count).to eq(1)
        end
      end
    end

    context "when the settle fails with a validation error" do
      before do
        allow(CatalogWallets::SettleDueGrantsService).to receive(:call)
          .and_return(BaseService::Result.new.single_validation_failure!(field: :base, error_code: "invalid"))
      end

      it "bills the due operation then fails without a retry" do
        expect { perform_job }.to raise_error(BaseService::ValidationFailure)
        expect(enqueued_jobs(only: [described_class])).to be_empty
        expect(operations.first.reload.processed_at).to eq(timestamp)
        expect(customer.invoices.count).to eq(1)
        expect(CatalogWalletTransaction.where(catalog_wallet:)).to be_empty
      end
    end
  end
end
