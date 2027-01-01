# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingOperations::ProcessService do
  subject(:result) { described_class.call(customer:, timestamp:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, timezone: "UTC") }
  let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 1, 1), consolidate_invoice:) }
  let(:consolidate_invoice) { false }
  let(:product) { create(:product, :fixed, organization:) }
  let(:billing_timing) { "arrears" }
  let(:billing_scope) { "cycle" }
  let(:rate_card) { create(:rate_card, organization:, product:, billing_timing:, currency: "USD", proration: true) }
  let(:rate) do
    create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 1), rate_properties: {"amount" => "31"})
  end
  let(:cursor) { Time.utc(2026, 2, 1) }
  let(:timestamp) { cursor }
  let(:target_cycle_started_at) { Time.utc(2026, 1, 1) }
  let(:contract_rate_card) do
    create(:contract_rate_card, organization:, contract:, rate_card:, billing_scope:, units: 1, next_billing_at: cursor,
      effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1))
  end
  let(:operation) do
    create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card:,
      action_type: contract_rate_card.periodic_billing_action, reason: "periodic_continuation",
      billing_at: cursor, target_cycle_started_at:)
  end

  before do
    rate
    contract_rate_card
    operation
  end

  it "reads due operations once when there are no units adjustments" do
    queries = capture_sql { result }

    expect(queries.grep(/DISTINCT ON \(billing_operations.contract_rate_card_id\)/).size).to eq(1)
    expect(result.invoices.sole.total_amount_cents).to eq(3100)
  end

  context "with a persisted segment window" do
    let(:customer) { create(:customer, organization:, timezone: "UTC", invoice_grace_period: 3) }
    let(:operation) do
      schedule = Billing::RateCards::BuildScheduleService.call!(contract_rate_card:).schedule
      planned_operation = BillingOperations::Schedule::PlannedOperation.from_obligation(schedule.obligation_at(Time.utc(2026, 1, 1)))
      BillingOperations::CreateService.call!(
        contract_rate_card:, action_type: "close_fixed_arrears", reason: :periodic_continuation, planned_operation:
      ).operation
    end

    before do
      rate.update!(rate_properties: {"amount" => "100"})
      contract_rate_card.terms.first.update!(units: 3)
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 15),
        rate_properties: {"amount" => "62"})
    end

    it "bills a pending segment created before units were saved" do
      operation.segments.sole.update!(units: nil)

      expect(result).to be_success
      expect(result.invoices.sole.fees.sole).to have_attributes(units: 3, amount_cents: 30_000)
      expect(operation.reload.processed_at).to eq(timestamp)
    end

    it "bills and refreshes the original plan without changing its coverage or billing again" do
      invoice = result.invoices.sole

      expect(result).to be_success
      expect(invoice).to be_draft
      expect(invoice.total_amount_cents).to eq(10_000) # One saved unit at the updated price.
      expect(invoice.fees.sole.rate_card_rate_id).to eq(rate.id)
      expect(invoice.fees.sole.properties).to include(
        "from_datetime" => Time.utc(2026, 1, 1).iso8601(6),
        "to_datetime" => BillingSegment.inclusive_end(Time.utc(2026, 2, 1)).iso8601(6)
      )
      expect(operation.reload).to have_attributes(
        coverage_started_at: Time.utc(2026, 1, 1), coverage_ended_at: Time.utc(2026, 2, 1)
      )
      expect(Invoices::RefreshDraftService.call(invoice:)).to be_success
      expect(invoice.reload.total_amount_cents).to eq(10_000) # One saved unit at the updated price.
      expect(invoice.fees.sole.rate_card_rate_id).to eq(rate.id)
      expect(invoice.fees.sole.properties).to include(
        "from_datetime" => Time.utc(2026, 1, 1).iso8601(6),
        "to_datetime" => BillingSegment.inclusive_end(Time.utc(2026, 2, 1)).iso8601(6)
      )
      expect(described_class.call!(customer:, timestamp:).invoices).to be_empty
      expect(operation.reload).to have_attributes(
        coverage_started_at: Time.utc(2026, 1, 1), coverage_ended_at: Time.utc(2026, 2, 1)
      )
    end
  end

  context "when the invoice bills a contract with a catalog wallet" do
    let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
    let(:customer) { create(:customer, organization:, timezone: "UTC", invoice_grace_period: 3) }
    let(:wallet_attributes) { {} }

    before { create(:catalog_wallet, organization:, customer:, contract:, **wallet_attributes) }

    it "flags the contract of the created draft for the clock without enqueueing a refresh" do
      expect { result }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

      expect(result.invoices.sole).to be_draft
      expect(result.invoices.sole.contracts).to eq([contract])
      expect(contract.reload.awaiting_wallet_refresh).to be(true)
      expect(customer.reload.awaiting_wallet_refresh).to be(false)
    end

    context "when catalog wallets are disabled" do
      let(:organization) { create(:organization, feature_flags: %w[product_catalog]) }

      it "does not flag the contract" do
        expect { result }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

        expect(result.invoices.sole).to be_draft
        expect(contract.reload.awaiting_wallet_refresh).to be(false)
      end
    end

    context "when the contract only has a terminated wallet" do
      let(:wallet_attributes) { {terminated_at: Time.current} }

      it "does not flag the contract" do
        expect { result }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

        expect(result.invoices.sole).to be_draft
        expect(contract.reload.awaiting_wallet_refresh).to be(false)
      end
    end

    context "when the customer has no grace period" do
      let(:customer) { create(:customer, organization:, timezone: "UTC") }

      it "finalizes the invoice and flags only the contract" do
        expect { result }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

        expect(result.invoices.sole).to be_finalized
        expect(contract.reload.awaiting_wallet_refresh).to be(true)
        expect(customer.reload.awaiting_wallet_refresh).to be(false)
      end
    end

    context "when the customer has an active v1 wallet" do
      before { create(:wallet, organization:, customer:) }

      it "flags both the customer and the contract" do
        result

        expect(customer.reload.awaiting_wallet_refresh).to be(true)
        expect(contract.reload.awaiting_wallet_refresh).to be(true)
      end
    end
  end

  context "when the pending operation has no saved segments" do
    let(:operation) do
      create(:billing_operation, organization:, customer:, contract_rate_card:,
        action_type: "close_fixed_arrears", reason: :periodic_continuation,
        billing_at: cursor, target_cycle_started_at:)
    end

    it "completes without an invoice and advances the clock" do
      expect(result).to be_success
      expect(operation.reload).to have_attributes(processed_at: timestamp, invoice_id: nil)
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 3, 1))
      expect(customer.invoices).to be_empty
    end
  end

  context "when the last catalog rate is discarded after planning" do
    before { rate.discard! }

    it "bills the saved plan and clears the cursor" do
      invoice = result.invoices.sole

      expect(result).to be_success
      expect(invoice.total_amount_cents).to eq(3_100)
      expect(invoice.fees.sole.rate_card_rate_id).to eq(rate.id)
      expect(invoice.fees.sole.properties).to include(
        "from_datetime" => Time.utc(2026, 1, 1).iso8601(6),
        "to_datetime" => BillingSegment.inclusive_end(Time.utc(2026, 2, 1)).iso8601(6)
      )
      expect(operation.reload).to have_attributes(
        processed_at: timestamp, coverage_started_at: Time.utc(2026, 1, 1), coverage_ended_at: Time.utc(2026, 2, 1)
      )
      expect(contract_rate_card.reload.next_billing_at).to be_nil
      expect(described_class.call!(customer:, timestamp:).invoices).to be_empty
    end
  end

  it "atomically records billed coverage and advances the cursor without future operations" do
    expect(BillingOperation.count).to eq(1)
    invoice = result.invoices.sole
    expect(result).to be_success
    expect(invoice).to be_finalized
    expect(invoice.total_amount_cents).to eq(3100)
    expect(invoice.billing_operations.sole).to have_attributes(
      action_type: "close_fixed_arrears", target_cycle_started_at: Time.utc(2026, 1, 1),
      billing_at: cursor, processed_at: timestamp, customer_id: customer.id
    )
    expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 3, 1))
    expect(contract_rate_card.billing_operations.pending).to be_empty
    expect(result.has_more_operations).to be(false)
    expect(described_class.call!(customer:, timestamp:).invoices).to be_empty
    expect(contract_rate_card.fees.count).to eq(1)
  end

  context "when resetting the billing clock fails" do
    let(:failure) { BaseService::Result.new.service_failure!(code: "invalid_billing_schedule", message: "Invalid billing schedule") }

    before do
      allow(ContractRateCards::ResetBillingClockService).to receive(:call!)
        .and_raise(BaseService::FailedResult.new(failure, "invalid billing schedule"))
    end

    it "rolls back the invoice and operation completion" do
      expect(result).to be_failure
      expect(operation.reload).to have_attributes(processed_at: nil, invoice_id: nil)
      expect(contract_rate_card.reload.next_billing_at).to eq(cursor)
      expect(customer.invoices).to be_empty
      expect(contract_rate_card.fees).to be_empty
    end
  end

  context "with an earlier units reconciliation" do
    let(:change) do
      create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "reconcile_advance_coverage",
        reason: :contract_units_change, billing_at: cursor - 1.day, target_cycle_started_at:, units: 2)
    end

    before { change }

    it "leaves reconciliation and the later periodic operation for coordinated processing" do
      expect(result.invoices).to be_empty
      expect(change.reload.processed_at).to be_nil
      expect(operation.reload.processed_at).to be_nil
    end
  end

  context "with a persisted periodic continuation operation" do
    let(:periodic_operation) { operation }

    it "completes the pending operation instead of reconstructing it from the cursor" do
      invoice = result.invoices.sole

      expect(invoice.total_amount_cents).to eq(3100)
      expect(invoice.billing_operations.sole.id).to eq(periodic_operation.id)
      expect(periodic_operation.reload.processed_at).to eq(timestamp)
      expect(contract_rate_card.billing_operations.count).to eq(1)
    end
  end

  context "with connections" do
    let(:gocardless) { create(:gocardless_customer, customer:, organization:, is_default: true) }
    let(:xero) { create(:xero_customer, customer:, organization:, is_default: true) }

    before do
      gocardless
      xero
    end

    context "when the multi_connection flag is enabled" do
      before { organization.enable_feature_flag!(:multi_connection) }

      it "snapshots the customer default connections on the contract invoice" do
        invoice = result.invoices.sole

        expect(invoice).to be_contract
        expect(invoice.invoice_connections).to match_array([
          have_attributes(category: "payment", payment_provider_customer_id: gocardless.id, integration_customer_id: nil),
          have_attributes(category: "accounting", payment_provider_customer_id: nil, integration_customer_id: xero.id)
        ])
      end

      context "when the contract overrides the customer default connections" do
        let(:moneyhash) { create(:moneyhash_customer, customer:, organization:) }

        before do
          create(:billing_object_connection, owner: contract, organization:, category: :payment,
            behavior: :specific, payment_provider_customer: moneyhash)
          create(:billing_object_connection, owner: contract, organization:, category: :accounting, behavior: :skip)
        end

        it "snapshots the pinned connection and leaves out the skipped category" do
          expect(result.invoices.sole.invoice_connections).to match_array([
            have_attributes(category: "payment", payment_provider_customer_id: moneyhash.id, integration_customer_id: nil)
          ])
        end
      end
    end

    context "when the multi_connection flag is disabled" do
      it "snapshots no connection" do
        expect(result.invoices.sole.invoice_connections).to be_empty
      end

      context "when the contract overrides the customer default connections" do
        before do
          create(:billing_object_connection, owner: contract, organization:, category: :payment,
            behavior: :specific, payment_provider_customer: create(:moneyhash_customer, customer:, organization:))
          create(:billing_object_connection, owner: contract, organization:, category: :accounting, behavior: :skip)
        end

        it "snapshots no connection" do
          expect(result).to be_success
          expect(result.invoices.sole.invoice_connections).to be_empty
        end
      end
    end
  end

  context "when a rate change splits fixed advance coverage already invoiced" do
    let(:billing_timing) { "advance" }
    let(:billing_scope) { "segment" }
    let(:target_cycle_started_at) { Time.utc(2026, 11, 1) }
    let(:cursor) { Time.utc(2026, 11, 20) }
    let(:cycle_end) { Time.utc(2026, 12, 1) }
    let(:boundary_rate) do
      create(:rate_card_rate, organization:, rate_card:, effective_from: cursor, rate_properties: {"amount" => "60"})
    end
    let(:operation) do
      boundary_rate
      create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card:, action_type: contract_rate_card.periodic_billing_action,
        billing_at: cursor, target_cycle_started_at:, coverage_started_at: cursor, coverage_ended_at: cycle_end)
    end
    let(:opening_operation) do
      create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card:, action_type: contract_rate_card.periodic_billing_action,
        billing_at: target_cycle_started_at, target_cycle_started_at:, coverage_started_at: target_cycle_started_at, coverage_ended_at: cursor)
    end

    around { |example| travel_to(Time.utc(2026, 11, 1)) { example.run } }

    before do
      opening_operation
      described_class.call!(customer:, timestamp: target_cycle_started_at)
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 11, 15), rate_properties: {"amount" => "60"})
    end

    it "invoices only the days after the earlier invoice's coverage end" do
      expect(opening_operation.reload).to have_attributes(coverage_ended_at: cursor, invoice_id: be_present)
      invoice = result.invoices.sole
      expect(invoice.total_amount_cents).to eq(2_200) # $60 × 11 remaining days / 30 November days.
      expect(invoice.fees.sole.properties).to include(
        "from_datetime" => cursor.iso8601(6), "to_datetime" => BillingSegment.inclusive_end(cycle_end).iso8601(6)
      )
      expect(operation.reload).to have_attributes(coverage_started_at: cursor, coverage_ended_at: cycle_end)
    end
  end

  context "with a late payment operation" do
    let(:operation) do
      create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card:,
        action_type: "close_fixed_arrears", reason: "late_payment",
        billing_at: cursor, target_cycle_started_at: Time.utc(2026, 1, 1))
    end

    it "processes the periodic action despite its reason" do
      expect(result.invoices.sole.total_amount_cents).to eq(3100)
      expect(operation.reload.processed_at).to eq(timestamp)
    end
  end

  context "with a pending activation operation" do
    let(:operation) { nil }
    let(:activation_operation) do
      create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card:, action_type: "close_fixed_arrears",
        reason: "contract_activation", billing_at: cursor, target_cycle_started_at: Time.utc(2026, 1, 1))
    end

    before { activation_operation }

    it "reuses the operation and does not create another on retry" do
      expect { result }.not_to change(BillingOperation, :count)
      expect(result.invoices.sole.billing_operations.sole.id).to eq(activation_operation.id)
      expect(activation_operation.reload).to have_attributes(processed_at: timestamp, billing_at: cursor)
      expect { described_class.call!(customer:, timestamp:) }.not_to change(BillingOperation, :count)
    end

    context "when the billing cursor has moved earlier" do
      let(:cursor) { Time.utc(2026, 1, 15) }
      let(:activation_operation) do
        create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card:, action_type: "close_fixed_arrears",
          reason: "contract_activation", billing_at: Time.utc(2026, 2, 1), target_cycle_started_at: Time.utc(2026, 1, 1))
      end

      before do
        create(:rate_card_rate, organization:, rate_card:, effective_from: cursor, rate_properties: {"amount" => "62"})
      end

      it "leaves a future stored operation pending instead of retiming it to the cursor" do
        expect(result.invoices).to be_empty
        expect(activation_operation.reload).to have_attributes(
          billing_at: Time.utc(2026, 2, 1), target_cycle_started_at: Time.utc(2026, 1, 1), processed_at: nil
        )
      end
    end

    context "when the operation is not due" do
      let(:cursor) { Time.utc(2026, 3, 1) }
      let(:timestamp) { cursor - 1.second }

      it "leaves the activation operation and cursor pending" do
        expect(result.invoices).to be_empty
        expect(activation_operation.reload.processed_at).to be_nil
        expect(contract_rate_card.reload.next_billing_at).to eq(cursor)
      end
    end

    context "when fee computation fails" do
      let(:failure) { BaseService::Result.new.single_validation_failure!(field: :base, error_code: "cannot_bill") }

      before do
        allow(BillingOperations::ComputeInvoiceService).to receive(:call!).and_raise(BaseService::FailedResult.new(failure, "cannot bill"))
      end

      it "rolls back the operation and cursor for retry" do
        expect(result).to be_failure
        expect(activation_operation.reload).to have_attributes(processed_at: nil, invoice_id: nil, billing_at: cursor)
        expect(contract_rate_card.reload.next_billing_at).to eq(cursor)
        expect(Invoice.where(customer:)).to be_empty
      end
    end

    context "when the cursor changes after the snapshot" do
      before do
        allow(described_class).to receive(:new).and_wrap_original do |original, **kwargs|
          service = original.call(**kwargs)
          allow(service).to receive(:due_operations).and_wrap_original do |load|
            load.call.to_a.tap { contract_rate_card.update!(next_billing_at: cursor + 1.day) }
          end
          service
        end
      end

      it "processes the persisted row despite a cursor change after snapshot" do
        expect(result.invoices.sole.total_amount_cents).to eq(3100)
        expect(activation_operation.reload).to have_attributes(processed_at: timestamp, billing_at: cursor)
        expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 3, 1))
      end
    end
  end

  context "when the cursor is not due yet" do
    let(:timestamp) { cursor - 1.second }

    it "does not create history or move the cursor" do
      expect(result.invoices).to be_empty
      expect(contract_rate_card.billing_operations.pending).to eq([operation])
      expect(contract_rate_card.reload.next_billing_at).to eq(cursor)
    end
  end

  context "when the cursor is due without a pending operation" do
    let(:operation) { nil }

    it "does not synthesize billing history or an invoice from the cursor" do
      expect(result.invoices).to be_empty
      expect(contract_rate_card.billing_operations).to be_empty
      expect(contract_rate_card.reload.next_billing_at).to eq(cursor)
    end
  end

  context "with only future, completed, or cancelled operations" do
    let(:operation) { nil }
    let(:future_operation) do
      create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "close_fixed_arrears",
        reason: "periodic_continuation", billing_at: cursor + 1.day,
        target_cycle_started_at: Time.utc(2026, 1, 1))
    end
    let(:completed_operation) do
      create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "close_fixed_arrears",
        reason: "periodic_continuation", billing_at: cursor - 1.day,
        target_cycle_started_at: Time.utc(2026, 1, 1), processed_at: cursor - 1.day)
    end
    let(:cancelled_operation) do
      create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "close_fixed_arrears",
        reason: "periodic_continuation", billing_at: cursor - 1.day,
        target_cycle_started_at: Time.utc(2026, 1, 1), cancelled_at: cursor - 1.day,
        cancellation_reason: BillingOperation::CANCELLATION_REASONS.fetch(:contract_termination))
    end

    before do
      future_operation
      completed_operation
      cancelled_operation
    end

    it "does not process or synthesize work from the cursor" do
      expect { result }.not_to change(BillingOperation, :count)

      expect(result.invoices).to be_empty
      expect(future_operation.reload).to have_attributes(processed_at: nil, cancelled_at: nil)
      expect(completed_operation.reload.processed_at).to eq(cursor - 1.day)
      expect(cancelled_operation.reload).to have_attributes(processed_at: nil, cancelled_at: cursor - 1.day)
      expect(contract_rate_card.reload.next_billing_at).to eq(cursor)
    end
  end

  context "with multiple overdue operations for one card" do
    let(:timestamp) { Time.utc(2026, 4, 1) }
    let(:later_operation) do
      create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card:,
        action_type: "close_fixed_arrears", reason: "periodic_continuation",
        billing_at: Time.utc(2026, 3, 1), target_cycle_started_at: Time.utc(2026, 2, 1))
    end

    before { later_operation }

    it "processes only the earliest pending operation for that card per call" do
      invoice = result.invoices.sole

      expect(invoice.total_amount_cents).to eq(3100)
      expect(operation.reload.processed_at).to eq(timestamp)
      expect(later_operation.reload.processed_at).to be_nil
      expect(contract_rate_card.billing_operations.count).to eq(2)
      expect(result.has_more_operations).to be(true)
    end

    context "with invoice consolidation" do
      let(:consolidate_invoice) { true }

      it "invoices the later operation's distinct coverage on the next call" do
        expect(result.invoices.sole.total_amount_cents).to eq(3100)

        expect(described_class.call!(customer:, timestamp:).invoices.sole.total_amount_cents).to eq(3100)
        expect(later_operation.reload.processed_at).to eq(timestamp)
        expect(contract_rate_card.fees.count).to eq(2)
      end
    end
  end

  context "with overdue work" do
    let(:timestamp) { Time.utc(2026, 4, 1) }

    before do
      create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card:, action_type: "close_fixed_arrears",
        reason: "periodic_continuation", billing_at: Time.utc(2026, 3, 1),
        target_cycle_started_at: Time.utc(2026, 2, 1))
    end

    it "processes one persisted obligation per card per call without skipping intervening cycles" do
      expect(result.invoices.sole.total_amount_cents).to eq(3100)
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 3, 1))
      expect(result.has_more_operations).to be(true)
      continuation = described_class.call!(customer:, timestamp:)
      expect(continuation.invoices.sole.total_amount_cents).to eq(3100)
      expect(continuation.has_more_operations).to be(false)
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 4, 1))
      expect(contract_rate_card.billing_operations.order(:billing_at).pluck(:target_cycle_started_at))
        .to eq([Time.utc(2026, 1, 1), Time.utc(2026, 2, 1)])
    end
  end

  context "when the stored cycle is unpriced but a later cycle has a price" do
    let(:operation) do
      create(:billing_operation, organization:, customer:, contract_rate_card:,
        action_type: "close_fixed_arrears", reason: "periodic_continuation",
        billing_at: cursor, target_cycle_started_at:)
    end
    let(:rate) do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 2, 15),
        rate_properties: {"amount" => "31"})
    end

    it "completes empty work and advances to the next priced obligation" do
      expect(result).to be_success
      expect(operation.reload).to have_attributes(processed_at: timestamp, invoice_id: nil)
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 3, 1))
      expect(contract_rate_card.fees).to be_empty
    end
  end

  context "when the stored arrears cycle is after contract end" do
    let(:contract) do
      create(:contract, organization:, customer:, started_at: Time.utc(2026, 1, 1),
        ended_at: Time.utc(2026, 1, 20))
    end
    let(:operation) do
      create(:billing_operation, organization:, customer:, contract_rate_card:,
        action_type: "close_fixed_arrears", billing_at: cursor,
        target_cycle_started_at: Time.utc(2026, 2, 1))
    end

    it "completes empty work and clears the exhausted cursor" do
      expect(result).to be_success
      expect(operation.reload).to have_attributes(processed_at: timestamp, invoice_id: nil)
      expect(contract_rate_card.reload.next_billing_at).to be_nil
      expect(contract_rate_card.fees).to be_empty
    end
  end

  context "when another customer is due" do
    let(:other_customer) { create(:customer, organization:) }
    let(:other_contract) { create(:contract, organization:, customer: other_customer) }
    let(:other_card) { create(:contract_rate_card, organization:, contract: other_contract, rate_card:, next_billing_at: cursor) }

    before do
      other_card
      create(:billing_operation, organization:, customer: other_customer, contract_rate_card: other_card,
        action_type: "close_fixed_arrears", reason: "periodic_continuation", billing_at: cursor,
        target_cycle_started_at: Time.utc(2026, 1, 1))
    end

    it "only processes the requested customer" do
      result
      expect(other_card.reload.next_billing_at).to eq(cursor)
      expect(other_card.billing_operations.pending.count).to eq(1)
    end
  end

  context "with a due reconciliation" do
    let(:reconciliation) do
      create(:billing_operation, organization:, customer:, contract_rate_card:,
        action_type: "reconcile_advance_coverage", reason: "rate_change",
        billing_at: cursor, target_cycle_started_at: Time.utc(2026, 1, 1))
    end

    before { reconciliation }

    it "bills the pending periodic operation while leaving reconciliation pending" do
      expect(result.invoices.sole.total_amount_cents).to eq(3100)
      expect(reconciliation.reload).to have_attributes(processed_at: nil, invoice_id: nil)
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 3, 1))
    end
  end

  context "when only a reconciliation is due" do
    let(:operation) { nil }
    let(:cursor) { Time.utc(2026, 3, 1) }
    let(:reconciliation) do
      create(:billing_operation, organization:, customer:, contract_rate_card:,
        action_type: "reconcile_advance_coverage", reason: "rate_change",
        billing_at: Time.utc(2026, 2, 1), target_cycle_started_at: Time.utc(2026, 1, 1))
    end

    before { reconciliation }

    it "creates no invoice or history and keeps the periodic cursor" do
      expect(described_class.call!(customer:, timestamp: Time.utc(2026, 2, 1)).invoices).to be_empty
      expect(reconciliation.reload.processed_at).to be_nil
      expect(contract_rate_card.reload.next_billing_at).to eq(cursor)
      expect(contract_rate_card.billing_operations).to eq([reconciliation])
    end
  end

  context "when the card is discarded" do
    before { contract_rate_card.discard! }

    it "does not bill its cursor" do
      expect(result.invoices).to be_empty
      expect(contract_rate_card.billing_operations).to eq([operation])
    end
  end

  context "when the cursor changes after the snapshot" do
    before do
      allow(described_class).to receive(:new).and_wrap_original do |original, **kwargs|
        service = original.call(**kwargs)
        allow(service).to receive(:due_operations).and_wrap_original do |load|
          load.call.to_a.tap { contract_rate_card.update!(next_billing_at: cursor + 1.day) }
        end
        service
      end
    end

    it "processes the pending operation despite a cursor change after snapshot" do
      expect(result.invoices.sole.total_amount_cents).to eq(3100)
      expect(contract_rate_card.billing_operations.sole.processed_at).to eq(timestamp)
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 3, 1))
    end
  end

  context "when an operation changes after the query snapshot" do
    let(:operation_changes) do
      {
        cancelled_at: timestamp,
        cancellation_reason: BillingOperation::CANCELLATION_REASONS.fetch(:contract_termination)
      }
    end

    before do
      allow(described_class).to receive(:new).and_wrap_original do |original, **kwargs|
        service = original.call(**kwargs)
        allow(service).to receive(:due_operations).and_wrap_original do |load|
          load.call.to_a.tap do
            # Simulate a concurrent writer without mutating the loaded snapshot record.
            # rubocop:disable Rails/SkipsModelValidations
            BillingOperation.where(id: operation.id).update_all(operation_changes)
            # rubocop:enable Rails/SkipsModelValidations
          end
        end
        service
      end
    end

    it "skips a pending operation cancelled after the snapshot" do
      expect(result.invoices).to be_empty
      expect(result.has_more_operations).to be(false)
      expect(operation.reload).to have_attributes(processed_at: nil, cancelled_at: timestamp)
      expect(contract_rate_card.fees).to be_empty
      expect(BillingOperation.count).to eq(1)
    end

    context "when it is completed after the snapshot" do
      let(:operation_changes) { {processed_at: timestamp} }

      it "does not process the already completed operation again" do
        expect(result.invoices).to be_empty
        expect(result.has_more_operations).to be(false)
        expect(operation.reload.processed_at).to eq(timestamp)
        expect(contract_rate_card.fees).to be_empty
        expect(BillingOperation.count).to eq(1)
      end
    end

    context "when its stored billing date changes but remains due" do
      let(:timestamp) { cursor + 1.day }
      let(:operation_changes) { {billing_at: cursor + 12.hours} }

      it "skips the operation whose billing date no longer matches the snapshot" do
        expect(result.invoices).to be_empty
        expect(result.has_more_operations).to be(false)
        expect(operation.reload).to have_attributes(processed_at: nil, billing_at: cursor + 12.hours)
        expect(contract_rate_card.fees).to be_empty
        expect(BillingOperation.count).to eq(1)
      end
    end
  end

  context "when fee computation fails" do
    let(:failure) { BaseService::Result.new.single_validation_failure!(field: :base, error_code: "cannot_bill") }

    before do
      allow(BillingOperations::ComputeInvoiceService).to receive(:call!).and_raise(BaseService::FailedResult.new(failure, "cannot bill"))
    end

    it "leaves the cursor for retry without output or history" do
      expect(result).to be_failure
      expect(contract_rate_card.reload.next_billing_at).to eq(cursor)
      expect(contract_rate_card.billing_operations).to eq([operation])
      expect(Invoice.where(customer:)).to be_empty
      expect(contract_rate_card.fees).to be_empty
    end
  end

  context "when advancing the cursor fails" do
    before do
      allow(BillingOperations::Schedule::BuildPlannedOperation).to receive(:call!).and_raise("cursor failed")
    end

    it "rolls back billing output and completed history" do
      expect { result }.to raise_error("cursor failed")
      expect(contract_rate_card.reload.next_billing_at).to eq(cursor)
      expect(contract_rate_card.billing_operations).to eq([operation])
      expect(Invoice.where(customer:)).to be_empty
      expect(contract_rate_card.fees).to be_empty
    end
  end

  context "when building the next schedule fails unexpectedly" do
    before do
      allow(Billing::RateCards::BuildScheduleService).to receive(:call!).and_raise("schedule failed")
    end

    it "rolls back billing instead of clearing the cursor" do
      expect { result }.to raise_error("schedule failed")
      expect(operation.reload.processed_at).to be_nil
      expect(contract_rate_card.reload.next_billing_at).to eq(cursor)
      expect(Invoice.where(customer:)).to be_empty
    end
  end

  context "when the contract ends or is terminated" do
    let(:contract) do
      create(:contract, organization:, customer:, started_at: Time.utc(2026, 1, 1), consolidate_invoice:, **contract_end)
    end

    context "with a planned end at the billing date" do
      let(:contract_end) { {ended_at: Time.utc(2026, 2, 1)} }

      it "clears the cursor" do
        result
        expect(contract_rate_card.reload.next_billing_at).to be_nil
      end
    end

    context "with a termination inside the next cycle" do
      let(:contract_end) { {status: :terminated, terminated_at: Time.utc(2026, 2, 15)} }

      it "moves the cursor to the close of the remaining partial cycle" do
        result
        expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 2, 15))
      end
    end

    context "with a termination after the planned end" do
      let(:contract_end) { {status: :terminated, ended_at: Time.utc(2026, 2, 10), terminated_at: Time.utc(2026, 2, 15)} }

      it "moves the cursor to the final close at the termination" do
        result
        expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 2, 15))
      end

      context "when the close at the planned end is processed" do
        let(:cursor) { Time.utc(2026, 2, 10) }
        let(:operation) do
          create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card:, action_type: "close_fixed_arrears",
            reason: "periodic_continuation", billing_at: cursor, target_cycle_started_at: Time.utc(2026, 2, 1))
        end

        it "clears the cursor without scheduling the completed coverage again" do
          result
          expect(contract_rate_card.reload.next_billing_at).to be_nil
          expect(BillingOperations::ScheduleService.call!(customer:, timestamp:).billing_operations).to be_empty
          expect(described_class.call!(customer:, timestamp:).invoices).to be_empty
          expect(contract_rate_card.fees.count).to eq(1)
        end
      end

      context "when the final close is processed" do
        let(:cursor) { Time.utc(2026, 2, 15) }
        let(:operation) do
          create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card:, action_type: "close_fixed_arrears",
            reason: "contract_termination", billing_at: cursor, target_cycle_started_at: Time.utc(2026, 2, 1))
        end

        it "clears the cursor" do
          result
          expect(contract_rate_card.reload.next_billing_at).to be_nil
        end
      end
    end
  end

  context "with an advance renewal whose cycle starts after the contract end" do
    let(:billing_timing) { "advance" }
    let(:contract) do
      create(:contract, organization:, customer:, started_at: Time.utc(2026, 1, 1), consolidate_invoice:,
        ended_at: Time.utc(2026, 2, 1))
    end
    let(:operation) do
      create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "renew_fixed_advance",
        reason: "periodic_continuation", billing_at: cursor, target_cycle_started_at: Time.utc(2026, 2, 1))
    end

    it "completes the obsolete renewal without billing and clears the cursor" do
      expect(result.invoices).to be_empty
      expect(operation.reload).to have_attributes(
        processed_at: timestamp, invoice_id: nil,
        coverage_started_at: Time.utc(2026, 2, 1), coverage_ended_at: Time.utc(2026, 3, 1)
      )
      expect(contract_rate_card.reload.next_billing_at).to be_nil
      expect(described_class.call!(customer:, timestamp:).invoices).to be_empty
    end
  end

  context "when billing produces no fees" do
    before do
      allow(BillingOperations::ComputeInvoiceService).to receive(:call!) do |segments_by_operation:, **|
        double(outputs: segments_by_operation.values.flatten(1).index_with { [] })
      end
    end

    it "records completion and advances without an empty invoice" do
      expect(result.invoices).to be_empty
      expect(Invoice.where(customer:)).to be_empty
      expect(contract_rate_card.billing_operations.sole).to have_attributes(processed_at: timestamp, invoice_id: nil)
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 3, 1))
    end
  end

  it "finalizes only after the billing transaction commits", transaction: false do
    depth = ActiveRecord::Base.connection.open_transactions
    allow(Invoices::FinalizeContractInvoiceService).to receive(:call!) do |invoice:|
      expect(ActiveRecord::Base.connection.open_transactions).to eq(depth)
      expect(invoice.billing_operations.sole.processed_at).to eq(timestamp)
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 3, 1))
    end
    expect(result.invoices.sole).to be_generating
    expect(Invoices::FinalizeContractInvoiceService).to have_received(:call!).once
  end

  context "when finalization fails after billing commits" do
    before { allow(Invoices::FinalizeContractInvoiceService).to receive(:call!).and_raise("finalization failed") }

    context "when a delayed activation is retried alongside a period-end renewal" do
      let(:customer) do
        create(:customer, organization:, timezone: "UTC", subscription_invoice_issuing_date_anchor: "current_period_end",
          subscription_invoice_issuing_date_adjustment: "keep_anchor")
      end
      let(:activation_contract) { create(:contract, organization:, customer:, started_at: contract.started_at) }
      let(:activation_card) do
        create(:contract_rate_card, organization:, contract: activation_contract, rate_card:, units: 1, next_billing_at: Time.utc(2026, 1, 25),
          effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1))
      end

      before do
        create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: activation_card,
          action_type: "close_fixed_arrears", reason: :contract_activation, billing_at: activation_card.next_billing_at, target_cycle_started_at:)
      end

      it "numbers invoices in order of their final issuing dates" do
        travel_to(Time.utc(2026, 1, 30, 12))
        expect { described_class.call!(customer:, timestamp: Time.current) }.to raise_error("finalization failed")
        allow(Invoices::FinalizeContractInvoiceService).to receive(:call!).and_call_original

        travel_to(Time.utc(2026, 2, 1, 12))
        described_class.call!(customer:, timestamp: Time.current)

        expect(customer.invoices.finalized.order(:sequential_id).pluck(:issuing_date)).to eq(
          [Date.new(2026, 1, 31), Date.new(2026, 2, 1)]
        )
      end
    end

    it "finalizes the existing invoice on retry without repeating billing" do
      expect { result }.to raise_error("finalization failed")
      expect(contract_rate_card.billing_operations.sole.processed_at).to eq(timestamp)
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 3, 1))
      allow(Invoices::FinalizeContractInvoiceService).to receive(:call!).and_call_original
      expect { described_class.call!(customer:, timestamp:) }
        .to not_change(Fee, :count)
        .and not_change(Invoice, :count)
        .and not_change(BillingOperation, :count)
      expect(Invoice.where(customer:).sole).to be_finalized
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 3, 1))
    end

    context "when another customer has an unfinished invoice" do
      let(:other_customer) { create(:customer, organization:) }
      let(:other_invoice) { create(:invoice, organization:, customer: other_customer, status: :generating, invoice_type: :contract) }
      let(:other_card) { create(:contract_rate_card, organization:, contract: create(:contract, organization:, customer: other_customer)) }

      before do
        create(:billing_operation, organization:, customer: other_customer, contract_rate_card: other_card,
          invoice: other_invoice, processed_at: timestamp)
      end

      it "only recovers the current customer's invoices" do
        expect { result }.to raise_error("finalization failed")
        allow(Invoices::FinalizeContractInvoiceService).to receive(:call!).and_call_original

        described_class.call!(customer:, timestamp:)

        expect(Invoice.where(customer:).sole).to be_finalized
        expect(other_invoice.reload).to be_generating
      end
    end
  end

  context "when finalizing regrouped advance fees fails" do
    let(:product) { create(:product, organization:) }
    let(:rate_card) do
      create(:rate_card, organization:, product:, billing_timing: "advance", display_on_invoice: false,
        regroup_paid_fees: "invoice", currency: "USD")
    end
    let(:invoice) { create(:invoice, organization:, customer:, status: :generating, invoice_type: :advance_charges, total_amount_cents: 100) }
    let(:operation) do
      create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "regroup_paid_fees",
        billing_at: cursor, target_cycle_started_at: Time.utc(2026, 1, 1), processed_at: timestamp, invoice:)
    end

    before { allow(Invoices::FinalizeAndPublishAdvanceChargesService).to receive(:call!).and_raise("finalization failed") }

    it "retries finalization even with no pending billing operation" do
      expect { result }.to raise_error("finalization failed")
      allow(Invoices::FinalizeAndPublishAdvanceChargesService).to receive(:call!).and_call_original

      expect { described_class.call!(customer:, timestamp:) }
        .to not_change(Fee, :count).and not_change(BillingOperation, :count)
      expect(invoice.reload).to be_finalized
    end
  end

  context "with two cards on separate contracts" do
    let(:other_contract) { create(:contract, organization:, customer:, started_at: contract.started_at, consolidate_invoice:) }
    let(:other_rate_card) { rate_card }
    let(:other_billing_at) { cursor }
    let(:other_reason) { :periodic_continuation }
    let(:other_card) do
      create(:contract_rate_card, organization:, contract: other_contract, rate_card: other_rate_card, units: 1,
        next_billing_at: other_billing_at, effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1))
    end
    let(:other_operation) do
      create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: other_card,
        action_type: "close_fixed_arrears", reason: other_reason, billing_at: other_billing_at,
        target_cycle_started_at:)
    end

    before { other_operation }

    it "keeps invoices separate for persisted operations" do
      expect(result.invoices.map(&:total_amount_cents)).to eq([3100, 3100])
    end

    context "when the second batch is computed" do
      let(:computed_invoices) { [] }
      let(:computed_operations) { [] }
      let(:previous_fees_loaded) { [] }
      let(:previous_operation_records_loaded) { [] }

      before do
        allow(BillingOperations::ComputeInvoiceService).to receive(:call!).and_wrap_original do |original, **args|
          if computed_invoices.any?
            previous_fees_loaded << computed_invoices.last.association(:fees).loaded?
            previous_operation_records_loaded.concat(computed_operations.last.map do |previous|
              previous.association(:segments).loaded? || previous.association(:contract_rate_card).loaded?
            end)
          end
          computed_invoices << args[:invoice]
          computed_operations << args[:segments_by_operation].keys
          original.call(**args)
        end
      end

      it "no longer holds the fees or the loaded records of the first batch" do
        expect(result.invoices.size).to eq(2)
        expect(previous_fees_loaded).to eq([false])
        expect(previous_operation_records_loaded).to eq([false])
      end
    end

    context "with consolidation" do
      let(:consolidate_invoice) { true }

      it "records each card's completed operation on the shared invoice" do
        invoice = result.invoices.sole
        expect(invoice.total_amount_cents).to eq(6200) # Two $31 cards.
        expect(invoice.billing_operations.pluck(:contract_rate_card_id)).to match_array([contract_rate_card.id, other_card.id])
        expect(other_card.reload.next_billing_at).to eq(Time.utc(2026, 3, 1))
      end

      it "validates the completed operations against the customer it bills instead of loading it again" do
        queries = ActiveRecord::Base.uncached { capture_sql { result } }

        expect(result.invoices.sole.billing_operations.count).to eq(2)
        # Finalizing the invoice reads its customer once; completing each operation reads none.
        expect(queries.grep(/FROM "customers" WHERE "customers"."id" = \$1 LIMIT/).size).to eq(1)
      end

      shared_examples "separate invoice groups" do
        it "links each operation to its own invoice" do
          expect(result).to be_success
          expect(result.invoices.size).to eq(2)
          expect(result.invoices.map { |invoice| invoice.fees.count }).to eq([1, 1])
          expect(operation.reload.invoice_id).not_to eq(other_operation.reload.invoice_id)
          expect(result.invoices.map(&:id)).to match_array([operation.invoice_id, other_operation.invoice_id])
        end
      end

      context "when one payment is late" do
        let(:other_reason) { :late_payment }

        it_behaves_like "separate invoice groups"
      end

      context "when billing instants fall on different customer-local dates" do
        let(:customer) { create(:customer, organization:, timezone: "America/New_York") }
        let(:target_cycle_started_at) { Time.utc(2026, 1, 1, 5) }
        let(:contract) { create(:contract, organization:, customer:, started_at: target_cycle_started_at, consolidate_invoice:) }
        let(:cursor) { Time.utc(2026, 2, 2, 4, 30) }
        let(:other_billing_at) { Time.utc(2026, 2, 2, 5, 30) }
        let(:timestamp) { other_billing_at }

        it_behaves_like "separate invoice groups"
      end

      context "when the currencies differ" do
        let(:other_rate_card) { create(:rate_card, organization:, product:, billing_timing:, currency: "EUR", proration: true) }
        let(:other_rate) do
          create(:rate_card_rate, organization:, rate_card: other_rate_card,
            effective_from: Time.utc(2026, 1, 1), rate_properties: {"amount" => "31"})
        end
        let(:other_operation) {
          other_rate
          super()
        }

        it_behaves_like "separate invoice groups"
      end

      context "when billing entities differ" do
        before { other_contract.update!(billing_entity: create(:billing_entity, organization:)) }

        it_behaves_like "separate invoice groups"
      end

      context "when purchase orders differ" do
        before do
          contract.update!(purchase_order_number: "PO-1")
          other_contract.update!(purchase_order_number: "PO-2")
        end

        it_behaves_like "separate invoice groups"

        it "sets the purchase order on each invoice" do
          expect(result.invoices.map(&:purchase_order_number)).to match_array(["PO-1", "PO-2"])
        end
      end

      context "with a default payment method" do
        let(:default_method) { create(:payment_method, organization:, customer:, is_default: true) }

        before { default_method }

        context "when the other contract explicitly selects the default" do
          before { other_contract.update!(payment_method: default_method, payment_method_type: "provider") }

          it "consolidates the operations" do
            expect(result.invoices.sole.billing_operations.pluck(:id)).to match_array([operation.id, other_operation.id])
          end
        end

        context "when the other contract explicitly selects another method" do
          let(:other_method) { create(:payment_method, organization:, customer:, is_default: false) }

          before { other_contract.update!(payment_method: other_method, payment_method_type: "provider") }

          it_behaves_like "separate invoice groups"
        end

        context "when the other contract uses manual payment" do
          before { other_contract.update!(payment_method_type: "manual") }

          it_behaves_like "separate invoice groups"
        end
      end

      context "without a default payment method" do
        before { other_contract.update!(payment_method_type: "manual") }

        it_behaves_like "separate invoice groups"
      end

      context "when the connections differ" do
        let(:stripe) { create(:stripe_customer, customer:, organization:, is_default: true) }
        let(:gocardless) { create(:gocardless_customer, customer:, organization:) }
        let(:pinned_connection) { gocardless }

        before do
          stripe
          create(:billing_object_connection, owner: other_contract, organization:, category: :payment,
            behavior: :specific, payment_provider_customer: pinned_connection)
        end

        context "when the multi_connection flag is enabled" do
          before { organization.enable_feature_flag!(:multi_connection) }

          it_behaves_like "separate invoice groups"

          it "snapshots each contract's connection on its own invoice" do
            result

            expect(operation.reload.invoice.invoice_connections.sole.payment_provider_customer_id).to eq(stripe.id)
            expect(other_operation.reload.invoice.invoice_connections.sole.payment_provider_customer_id).to eq(gocardless.id)
          end

          context "when the other contract pins the customer default" do
            let(:pinned_connection) { stripe }

            it "consolidates the operations" do
              expect(result.invoices.sole.billing_operations.pluck(:id)).to match_array([operation.id, other_operation.id])
            end
          end
        end

        context "when the multi_connection flag is disabled" do
          it "consolidates the operations without snapshotting connections" do
            invoice = result.invoices.sole

            expect(invoice.billing_operations.pluck(:id)).to match_array([operation.id, other_operation.id])
            expect(invoice.invoice_connections).to be_empty
          end
        end
      end

      context "when both contracts select custom sections" do
        let(:first_section) { create(:invoice_custom_section, organization:) }
        let(:second_section) { create(:invoice_custom_section, organization:) }

        before do
          create(:contract_applied_invoice_custom_section, organization:, contract:, invoice_custom_section: first_section)
          create(:contract_applied_invoice_custom_section, organization:, contract: other_contract, invoice_custom_section: second_section)
        end

        it "applies both selections to the consolidated invoice" do
          expect(result.invoices.sole.applied_invoice_custom_sections.pluck(:code)).to match_array([first_section.code, second_section.code])
        end
      end

      it "loads the rates both schedules read in one query" do
        rate_queries = capture_sql { result }.grep(/FROM "rate_card_rates" WHERE.*"rate_card_id"/)

        expect(rate_queries.size).to eq(1)
      end

      context "when each card has its own rate card" do
        let(:other_rate_card) { create(:rate_card, organization:, product:, billing_timing:, currency: "USD", proration: true) }
        let(:other_rate) do
          create(:rate_card_rate, organization:, rate_card: other_rate_card,
            effective_from: Time.utc(2026, 1, 1), rate_properties: {"amount" => "40"})
        end
        let(:other_operation) {
          other_rate
          super()
        }

        it "bills and taxes each segment from the rates its own card loaded" do
          queries = ActiveRecord::Base.uncached { capture_sql { result } }

          expect(result.invoices.sole.fees.map(&:amount_cents)).to match_array([3100, 4000])
          # Once to group the due operations, once for the locked batch: the segments' taxes read none.
          expect(queries.grep(/FROM "rate_cards" WHERE/).size).to eq(2)
          expect(queries.grep(/FROM "rate_card_rates" WHERE "rate_card_rates"."id"/)).to be_empty
        end
      end

      context "when a phase overrides the first card's rate" do
        let(:override) { create(:rate_override, organization:, rate_properties: {"amount" => "17"}) }
        let(:operation) {
          create(:rate_phase, :contract_level, organization:, contract_rate_card:, rate_override: override)
          super()
        }

        it "bills the override its card's phases loaded" do
          queries = ActiveRecord::Base.uncached { capture_sql { result } }

          expect(result.invoices.sole.fees.map(&:amount_cents)).to match_array([1700, 3100]) # $17 override, $31 rate.
          expect(queries.grep(/FROM "rate_overrides" WHERE/).size).to eq(1)
        end

        context "when the override has since been discarded" do
          before { override.discard! }

          it "bills the saved override, which the phase no longer lists" do
            expect(result.invoices.sole.fees.map(&:amount_cents)).to match_array([1700, 3100])
          end
        end
      end

      context "when a saved segment's rate has since been discarded" do
        before do
          operation
          other_operation
          rate.discard!
        end

        it "bills the saved rate, which the card no longer lists, loaded once for both segments" do
          queries = ActiveRecord::Base.uncached { capture_sql { result } }

          expect(result.invoices.sole.total_amount_cents).to eq(6200) # Two $31 cards, at the saved rate.
          expect(queries.grep(/FROM "rate_card_rates" WHERE "rate_card_rates"."id"/).size).to eq(1)
        end
      end

      it "loads terms once for the batch and bills both fixed cards" do
        queries = capture_sql { result }

        expect(result).to be_success
        expect(result.invoices.sole.total_amount_cents).to eq(6200) # Two $31 cards.
        expect(result.invoices.sole.fees.map(&:amount_cents)).to match_array([3100, 3100])
        expect(queries.grep(/SELECT .*FROM "contract_rate_cards_terms"/).size).to eq(1)
      end

      context "with custom pricing units" do
        let(:pricing_unit) { create(:pricing_unit, organization:, code: "credits") }
        let(:rate) do
          create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 1),
            rate_properties: {"amount" => "31"}, applied_pricing_unit_conversion_rate: 1)
        end
        let(:rate_card) do
          create(:rate_card, organization:, product:, billing_timing:, currency: "USD", proration: true,
            applied_pricing_unit_code: pricing_unit.code)
        end

        it "loads pricing units once for all cards and builds slices without organization lookups" do
          build_queries = []
          allow(BillingSegments::BuildService).to receive(:call!).and_wrap_original do |original, **attributes|
            resolution = nil
            build_queries.concat(capture_sql { resolution = original.call(**attributes) })
            resolution
          end

          queries = capture_sql { result }

          expect(result.invoices.sole.fees.map { it.pricing_unit_usage.pricing_unit_id }).to eq([pricing_unit.id, pricing_unit.id])
          expect(queries.grep(/FROM "pricing_units"/).size).to eq(1)
          expect(build_queries.grep(/FROM "(organizations|pricing_units)"/)).to be_empty
        end
      end

      context "with filtered metered products" do
        let(:metric) { create(:sum_billable_metric, organization:, recurring: true, field_name: "units") }
        let(:product) { create(:product, organization:, billable_metric: metric) }
        let(:filter_key) { create(:billable_metric_filter, organization:, billable_metric: metric, key: "region", values: %w[eu us]) }
        let(:product_filter) { create(:product_filter, organization:, product:) }

        before do
          create(:product_filter_value, organization:, product_filter:, billable_metric_filter: filter_key, value: "eu")
          [contract, other_contract].each do |target_contract|
            create(:event, organization:, customer:, code: metric.code, external_subscription_id: target_contract.external_id,
              timestamp: Time.utc(2026, 1, 10), properties: {"units" => 1, "region" => "eu"})
          end
        end

        it "loads product filters once for all invoice targets" do
          queries = capture_sql { result }

          expect(result).to be_success
          expect(queries.grep(/FROM "product_filters"/).size).to eq(1)
        end

        context "when the rate card prices a filter" do
          let(:rate_card) do
            create(:rate_card, organization:, product:, product_filter:, billing_timing:, currency: "USD", proration: true)
          end
          let(:segments) { [] }

          before do
            allow(BillingOperations::ComputeInvoiceService).to receive(:call!).and_wrap_original do |original, **args|
              segments.concat(args[:segments_by_operation].values.flatten)
              original.call(**args)
            end
          end

          it "gives each card the filter its product loaded" do
            queries = capture_sql { result }

            expect(result).to be_success
            expect(segments.size).to eq(2)
            expect(segments).to all(satisfy { |segment|
              card = segment.contract_rate_card
              card.rate_card.product_filter.equal?(card.product.filters.sole)
            })
            expect(queries.grep(/FROM "product_filters"/).size).to eq(1)
          end

          context "when the filters both rate cards price have since been discarded" do
            let(:other_product_filter) { create(:product_filter, organization:, product:) }
            let(:other_rate_card) do
              create(:rate_card, organization:, product:, product_filter: other_product_filter, billing_timing:,
                currency: "USD", proration: true)
            end
            let(:other_rate) do
              create(:rate_card_rate, organization:, rate_card: other_rate_card,
                effective_from: Time.utc(2026, 1, 1), rate_properties: {"amount" => "31"})
            end
            let(:other_operation) {
              other_rate
              super()
            }

            before do
              create(:product_filter_value, organization:, product_filter: other_product_filter, billable_metric_filter: filter_key, value: "us")
              operation
              other_operation
              [product_filter, other_product_filter].each(&:discard!)
            end

            it "loads both filters and their values once, which their product no longer lists" do
              queries = ActiveRecord::Base.uncached { capture_sql { result } }

              expect(result).to be_success
              expect(segments.map { it.contract_rate_card.rate_card.product_filter }).to match_array([product_filter, other_product_filter])
              expect(queries.grep(/FROM "product_filters" WHERE "product_filters"."id"/).size).to eq(1)
              expect(queries.grep(/FROM "product_filter_values" WHERE/).size).to eq(1)
            end
          end
        end
      end
    end
  end

  context "with two known prices in one cycle" do
    let(:billing_scope) { "segment" }
    let(:cursor) { Time.utc(2026, 1, 15) }
    let(:later_rate) do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 15), rate_properties: {"amount" => "62"})
    end
    let(:operation) do
      later_rate
      create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card:,
        action_type: contract_rate_card.periodic_billing_action, reason: "periodic_continuation",
        billing_at: cursor, target_cycle_started_at:, coverage_started_at: Time.utc(2026, 1, 1),
        coverage_ended_at: Time.utc(2026, 1, 15))
    end
    let(:closing_operation) do
      create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card:, action_type: "close_fixed_arrears",
        reason: "periodic_continuation", billing_at: Time.utc(2026, 2, 1),
        target_cycle_started_at: Time.utc(2026, 1, 1),
        coverage_started_at: Time.utc(2026, 1, 15), coverage_ended_at: Time.utc(2026, 2, 1))
    end

    before do
      closing_operation
    end

    it "bills each arrears slice exactly once" do
      first_invoice = result.invoices.sole
      expect(first_invoice.total_amount_cents).to eq(1400) # $31 * 14 / 31 days.
      expect(first_invoice.fees.sole.properties).to include(
        "from_datetime" => Time.utc(2026, 1, 1).iso8601(6),
        "to_datetime" => BillingSegment.inclusive_end(Time.utc(2026, 1, 15)).iso8601(6)
      )
      expect(operation.reload).to have_attributes(invoice_id: first_invoice.id, processed_at: cursor)
      expect(first_invoice.billing_operations.pluck(:id)).to eq([operation.id])
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 2, 1))
      second_invoice = described_class.call!(customer:, timestamp: Time.utc(2026, 2, 1)).invoices.sole
      expect(second_invoice.total_amount_cents).to eq(3400) # $62 * 17 / 31 days.
      expect(second_invoice.fees.sole.properties).to include(
        "from_datetime" => Time.utc(2026, 1, 15).iso8601(6),
        "to_datetime" => BillingSegment.inclusive_end(Time.utc(2026, 2, 1)).iso8601(6)
      )
      expect(closing_operation.reload).to have_attributes(invoice_id: second_invoice.id, processed_at: Time.utc(2026, 2, 1))
      expect(second_invoice.billing_operations.pluck(:id)).to eq([closing_operation.id])
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 3, 1))
      expect(described_class.call!(customer:, timestamp: Time.utc(2026, 2, 1)).invoices).to be_empty
      expect(contract_rate_card.billing_operations.order(:billing_at).pluck(:target_cycle_started_at)).to eq([Time.utc(2026, 1, 1)] * 2)
    end

    context "with advance billing" do
      let(:billing_timing) { "advance" }
      let(:cursor) { Time.utc(2026, 1, 1) }
      let(:second_operation) do
        create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card:, action_type: "renew_fixed_advance",
          reason: "periodic_continuation", billing_at: Time.utc(2026, 1, 15),
          target_cycle_started_at: Time.utc(2026, 1, 1),
          coverage_started_at: Time.utc(2026, 1, 15), coverage_ended_at: Time.utc(2026, 2, 1))
      end

      before { second_operation }

      it "advances through both purchased slices before the next cycle" do
        first_invoice = result.invoices.sole
        expect(first_invoice.total_amount_cents).to eq(1400) # $31 * 14 / 31 days.
        expect(first_invoice.fees.sole.properties).to include(
          "from_datetime" => Time.utc(2026, 1, 1).iso8601(6),
          "to_datetime" => BillingSegment.inclusive_end(Time.utc(2026, 1, 15)).iso8601(6)
        )
        expect(operation.reload).to have_attributes(invoice_id: first_invoice.id, processed_at: cursor)
        expect(first_invoice.billing_operations.pluck(:id)).to eq([operation.id])
        expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 1, 15))
        second_invoice = described_class.call!(customer:, timestamp: Time.utc(2026, 1, 15)).invoices.sole
        expect(second_invoice.total_amount_cents).to eq(3400) # $62 * 17 / 31 days.
        expect(second_invoice.fees.sole.properties).to include(
          "from_datetime" => Time.utc(2026, 1, 15).iso8601(6),
          "to_datetime" => BillingSegment.inclusive_end(Time.utc(2026, 2, 1)).iso8601(6)
        )
        expect(second_operation.reload).to have_attributes(invoice_id: second_invoice.id, processed_at: Time.utc(2026, 1, 15))
        expect(second_invoice.billing_operations.pluck(:id)).to eq([second_operation.id])
        expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 2, 1))
        expect(described_class.call!(customer:, timestamp: Time.utc(2026, 1, 15)).invoices).to be_empty
      end
    end
  end

  context "when a rate is inserted after an advance operation was planned" do
    let(:billing_scope) { "segment" }
    let(:billing_timing) { "advance" }
    let(:cursor) { Time.utc(2026, 1, 1) }
    let(:operation) do
      schedule = Billing::RateCards::BuildScheduleService.call!(contract_rate_card:).schedule
      plan = BillingOperations::Schedule::BuildPlannedOperation.call!(schedule:, at: cursor).planned_operation
      BillingOperations::CreateService.call!(contract_rate_card:, action_type: "renew_fixed_advance",
        reason: "contract_activation", planned_operation: plan).operation
    end

    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 15), rate_properties: {"amount" => "62"})
    end

    it "keeps the original coverage and price despite the later split" do
      expect(operation.coverage_ended_at).to eq(Time.utc(2026, 2, 1))
      first_invoice = result.invoices.sole
      expect(first_invoice.total_amount_cents).to eq(3100)
      expect(first_invoice.fees.sole.properties).to include(
        "from_datetime" => Time.utc(2026, 1, 1).iso8601(6),
        "to_datetime" => BillingSegment.inclusive_end(Time.utc(2026, 2, 1)).iso8601(6)
      )
      expect(operation.reload).to have_attributes(
        coverage_started_at: Time.utc(2026, 1, 1), coverage_ended_at: Time.utc(2026, 2, 1)
      )
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 2, 1))
      expect(described_class.call!(customer:, timestamp: Time.utc(2026, 1, 15)).invoices).to be_empty
    end

    context "when cursor advancement fails" do
      before do
        allow(BillingOperations::Schedule::BuildPlannedOperation).to receive(:call!).and_raise("cursor failed")
      end

      it "rolls back the corrected coverage and invoice" do
        expect { result }.to raise_error("cursor failed")
        expect(operation.reload).to have_attributes(coverage_ended_at: Time.utc(2026, 2, 1), processed_at: nil)
        expect(Invoice.where(customer:)).to be_empty
      end
    end
  end

  context "with cycle-scoped advance billing and two known prices" do
    let(:billing_timing) { "advance" }
    let(:cursor) { Time.utc(2026, 1, 1) }

    let(:later_rate) do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 15),
        rate_properties: {"amount" => "62"})
    end
    let(:operation) {
      later_rate
      super()
    }

    it "purchases both priced slices once at the cycle opening" do
      invoice = result.invoices.sole

      expect(invoice.total_amount_cents).to eq(1400 + 3400) # $31 * 14/31 days, then $62 * 17/31 days.
      expect(invoice.fees.order(:amount_cents).pluck(:amount_cents)).to eq([1400, 3400])
      expect(invoice.fees.order(:amount_cents).map { |fee| fee.properties.values_at("from_datetime", "to_datetime") }).to eq([
        [Time.utc(2026, 1, 1).iso8601(6), BillingSegment.inclusive_end(Time.utc(2026, 1, 15)).iso8601(6)],
        [Time.utc(2026, 1, 15).iso8601(6), BillingSegment.inclusive_end(Time.utc(2026, 2, 1)).iso8601(6)]
      ])
      expect(invoice.billing_operations.sole.id).to eq(operation.id)
      expect(operation.reload.processed_at).to eq(cursor)
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 2, 1))
      expect(described_class.call!(customer:, timestamp: Time.utc(2026, 1, 15)).invoices).to be_empty
      expect(contract_rate_card.fees.count).to eq(2)
    end
  end

  context "with cycle-scoped arrears billing and two known prices" do
    let(:later_rate) do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 15),
        rate_properties: {"amount" => "62"})
    end
    let(:operation) {
      later_rate
      super()
    }

    it "bills both priced slices once at the cycle close" do
      invoice = result.invoices.sole

      expect(invoice.total_amount_cents).to eq(1400 + 3400) # $31 * 14/31 days, then $62 * 17/31 days.
      expect(invoice.fees.order(:amount_cents).pluck(:amount_cents)).to eq([1400, 3400])
      expect(invoice.fees.order(:amount_cents).map { |fee| fee.properties.values_at("from_datetime", "to_datetime") }).to eq([
        [Time.utc(2026, 1, 1).iso8601(6), BillingSegment.inclusive_end(Time.utc(2026, 1, 15)).iso8601(6)],
        [Time.utc(2026, 1, 15).iso8601(6), BillingSegment.inclusive_end(Time.utc(2026, 2, 1)).iso8601(6)]
      ])
      expect(invoice.billing_operations.sole.id).to eq(operation.id)
      expect(operation.reload.processed_at).to eq(cursor)
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 3, 1))
      expect(described_class.call!(customer:, timestamp: cursor).invoices).to be_empty
      expect(contract_rate_card.fees.count).to eq(2)
    end

    context "when computing the second fee fails" do
      let(:failure) { BaseService::Result.new.single_validation_failure!(field: :base, error_code: "cannot_bill") }

      before do
        calls = 0
        allow(BillingOperations::Fees::ComputeService).to receive(:call!).and_wrap_original do |original, **attributes|
          calls += 1
          raise BaseService::FailedResult.new(failure, "cannot bill") if calls == 2

          original.call(**attributes)
        end
      end

      it "rolls back the first fee, invoice, operation and cursor" do
        expect(result).to be_failure
        expect(Invoice.where(customer:)).to be_empty
        expect(contract_rate_card.fees).to be_empty
        expect(operation.reload).to have_attributes(processed_at: nil, invoice_id: nil)
        expect(contract_rate_card.reload.next_billing_at).to eq(cursor)
      end
    end
  end

  context "with metered arrears" do
    let(:metric) { create(:billable_metric, organization:, aggregation_type: :count_agg) }
    let(:product) { create(:product, :metered, organization:, billable_metric: metric) }
    let(:rate_card) { create(:rate_card, organization:, product:, currency: "USD") }

    before do
      create(:event, organization:, customer:, external_subscription_id: contract.external_id,
        code: metric.code, timestamp: Time.utc(2026, 1, 10), properties: {})
    end

    it "records usage billing and advances its cursor" do
      expect(result.invoices.sole.fees.sole).to have_attributes(units: 1, amount_cents: 3100)
      expect(contract_rate_card.billing_operations.sole.action_type).to eq("close_metered_arrears")
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 3, 1))
    end
  end

  context "with a draft invoice" do
    let(:customer) { create(:customer, organization:, timezone: "UTC", invoice_grace_period: 3) }

    it "enqueues draft notifications and records the expected finalization date" do
      invoice = result.invoices.sole

      expect(invoice).to have_attributes(status: "draft", expected_finalization_date: Date.new(2026, 2, 4))
      expect(operation.reload).to have_attributes(invoice_id: invoice.id, processed_at: timestamp)
      expect(SendWebhookJob).to have_been_enqueued.with("invoice.drafted", invoice)
      expect(SendWebhookJob).to have_been_enqueued.with("invoice.ready_to_finalize", invoice)
    end

    context "when the customer keeps the subscription anchor" do
      let(:customer) do
        create(:customer, organization:, timezone: "UTC", invoice_grace_period: 3,
          subscription_invoice_issuing_date_adjustment: "keep_anchor")
      end
      let(:operation) do
        create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 15),
          rate_properties: {"amount" => "62"})
        super()
      end

      it "keeps the billing day for an on-time renewal spanning two rates" do
        invoice = result.invoices.sole

        expect(operation.segments.size).to eq(2)
        expect(invoice).to be_recurring
        expect(invoice.issuing_date).to eq(Date.new(2026, 2, 1))
        expect(invoice.expected_finalization_date).to eq(Date.new(2026, 2, 4)) # Feb 1 + 3 days
        expect(invoice.payment_due_date).to eq(invoice.issuing_date)
      end

      context "when catching up a missed renewal" do
        let(:timestamp) { cursor + 1.day }

        it "projects the issue date from the processing day" do
          invoice = result.invoices.sole

          expect(operation.segments.size).to eq(2)
          expect(invoice).not_to be_recurring
          expect(invoice.issuing_date).to eq(Date.new(2026, 2, 5)) # Feb 2 + 3 days
        end
      end
    end
  end

  context "when the contract billing entity has a grace period" do
    let(:customer) { create(:customer, organization:, timezone: "UTC", invoice_grace_period: nil) }
    let(:billing_entity) { create(:billing_entity, organization:, invoice_grace_period: 3) }

    before { contract.update!(billing_entity:) }

    it "uses that billing entity's grace period" do
      expect(result.invoices.sole).to have_attributes(
        billing_entity:, status: "draft", expected_finalization_date: Date.new(2026, 2, 4)
      )
    end
  end

  context "with invoice custom sections" do
    let(:section) { create(:invoice_custom_section, organization:) }

    context "when the contract selects a section" do
      before { create(:contract_applied_invoice_custom_section, organization:, contract:, invoice_custom_section: section) }

      it "copies the selection onto the invoice" do
        expect(result.invoices.sole.applied_invoice_custom_sections.pluck(:code)).to eq([section.code])
      end
    end

    context "when the contract has no selection" do
      before do
        create(:billing_entity_applied_invoice_custom_section, organization:,
          billing_entity: customer.billing_entity, invoice_custom_section: section)
      end

      it "uses the customer billing entity's fallback" do
        expect(result.invoices.sole.applied_invoice_custom_sections.pluck(:code)).to eq([section.code])
      end

      context "when the contract skips sections" do
        before { contract.update!(skip_invoice_custom_sections: true) }

        it "does not apply the fallback" do
          expect(result.invoices.sole.applied_invoice_custom_sections).to be_empty
        end
      end
    end
  end

  context "with metered arrears and a grace period" do
    let(:customer) { create(:customer, organization:, timezone: "UTC", invoice_grace_period: 3) }
    let(:metric) { create(:billable_metric, organization:, aggregation_type: :count_agg) }
    let(:product) { create(:product, :metered, organization:, billable_metric: metric) }
    let(:rate_card) { create(:rate_card, organization:, product:, currency: "USD") }
    let(:late_event) do
      create(:event, organization:, customer:, external_subscription_id: contract.external_id,
        code: metric.code, timestamp: Time.utc(2026, 1, 10), properties: {})
    end
    let(:outside_events) do
      [Time.utc(2025, 12, 31), Time.utc(2026, 2, 2)].each do |event_time|
        create(:event, organization:, customer:, external_subscription_id: contract.external_id,
          code: metric.code, timestamp: event_time, properties: {})
      end
    end

    around { |example| travel_to(Time.utc(2026, 2, 1, 12)) { example.run } }

    before { outside_events }

    it "keeps an empty draft and refreshes its original coverage when late usage arrives" do
      invoice = result.invoices.sole
      expect(invoice).to be_draft
      expect(invoice.fees).to be_empty
      expect(operation.reload).to have_attributes(invoice_id: invoice.id, processed_at: timestamp)
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 3, 1))

      late_event
      expect(Invoices::RefreshDraftService.call(invoice:)).to be_success
      expect(invoice.reload.fees.sole).to have_attributes(units: 1, amount_cents: 3100)
      expect(invoice.total_amount_cents).to eq(3100)
      expect(invoice.billing_operations.pluck(:id)).to eq([operation.id])
      expect(Invoice.where(customer:).pluck(:id)).to eq([invoice.id])
      expect(BillingOperation.count).to eq(1)
    end

    context "without a grace period" do
      let(:customer) { create(:customer, organization:, timezone: "UTC", invoice_grace_period: 0) }

      it "completes an empty operation without an invoice" do
        expect(result.invoices).to be_empty
        expect(operation.reload).to have_attributes(invoice_id: nil, processed_at: timestamp)
        expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 3, 1))
      end
    end

    context "with a consolidated priced card" do
      let(:consolidate_invoice) { true }
      let(:fixed_product) { create(:product, :fixed, organization:) }
      let(:fixed_rate_card) { create(:rate_card, organization:, product: fixed_product, currency: "USD", proration: true) }
      let(:fixed_card) do
        create(:contract_rate_card, organization:, contract:, rate_card: fixed_rate_card, units: 1,
          next_billing_at: cursor, effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1))
      end
      let(:fixed_operation) do
        create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: fixed_card,
          action_type: "close_fixed_arrears", reason: "periodic_continuation",
          billing_at: cursor, target_cycle_started_at: Time.utc(2026, 1, 1))
      end

      before do
        create(:rate_card_rate, organization:, rate_card: fixed_rate_card,
          effective_from: Time.utc(2026, 1, 1), rate_properties: {"amount" => "31"})
        fixed_operation
      end

      it "refreshes both covered operations without billing adjacent cycles" do
        invoice = result.invoices.sole
        expect(invoice).to be_draft
        expect(invoice.total_amount_cents).to eq(3100)
        expect(invoice.billing_operations.pluck(:id)).to match_array([operation.id, fixed_operation.id])
        expect(invoice.fees.sole.contract_rate_card_id).to eq(fixed_card.id)

        late_event
        expect(Invoices::RefreshDraftService.call(invoice:)).to be_success
        expect(invoice.reload.total_amount_cents).to eq(6200) # $31 fixed + one $31 usage event.
        expect(invoice.fees.order(:amount_cents).pluck(:contract_rate_card_id)).to match_array([contract_rate_card.id, fixed_card.id])
        expect(invoice.fees.find_by!(contract_rate_card:).units).to eq(1)
        expect(invoice.billing_operations.pluck(:id)).to match_array([operation.id, fixed_operation.id])
        expect(Invoice.where(customer:).pluck(:id)).to eq([invoice.id])
        expect(BillingOperation.count).to eq(2)
      end

      context "without a grace period" do
        let(:customer) do
          create(:customer, organization:, timezone: "UTC", invoice_grace_period: 0,
            subscription_invoice_issuing_date_anchor: "current_period_end", subscription_invoice_issuing_date_adjustment: "keep_anchor")
        end

        it "links only the operation that produced a fee and keeps its renewal anchor" do
          invoice = result.invoices.sole
          expect(invoice).to be_finalized
          expect(invoice.issuing_date).to eq(Date.new(2026, 1, 31))
          expect(invoice.billing_operations.pluck(:id)).to eq([fixed_operation.id])
          expect(operation.reload).to have_attributes(invoice_id: nil, processed_at: timestamp)
        end

        context "when only a termination produces a fee" do
          let(:fixed_operation) do
            create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: fixed_card,
              action_type: "close_fixed_arrears", reason: :contract_termination, billing_at: cursor, target_cycle_started_at:)
          end

          it "does not anchor the invoice to the empty renewal" do
            invoice = result.invoices.sole

            expect(invoice.billing_operations).to eq([fixed_operation])
            expect(invoice).not_to be_recurring
            expect(invoice.issuing_date).to eq(Date.new(2026, 2, 1))
            expect(invoice.payment_due_date).to eq(Date.new(2026, 2, 1))
          end
        end
      end

      context "with an obsolete renewal in the batch" do
        let(:ended_contract) do
          create(:contract, organization:, customer:, started_at: Time.utc(2026, 1, 1),
            ended_at: cursor, consolidate_invoice: true)
        end
        let(:advance_rate_card) { create(:rate_card, :advance, organization:, product: fixed_product, currency: "USD") }
        let(:ended_card) do
          create(:contract_rate_card, organization:, contract: ended_contract, rate_card: advance_rate_card,
            next_billing_at: cursor, effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1))
        end
        let(:obsolete_operation) do
          create(:billing_operation, organization:, customer:, contract_rate_card: ended_card,
            action_type: "renew_fixed_advance", reason: "periodic_continuation",
            billing_at: cursor, target_cycle_started_at: cursor)
        end

        before { obsolete_operation }

        it "does not link an operation with no resolved coverage" do
          invoice = result.invoices.sole
          expect(invoice.billing_operations.pluck(:id)).to match_array([operation.id, fixed_operation.id])
          expect(obsolete_operation.reload).to have_attributes(invoice_id: nil, processed_at: timestamp)
          expect(ended_card.reload.next_billing_at).to be_nil
        end
      end
    end
  end

  context "with a prorated metered segment of a card captured in another timezone" do
    let(:customer) { create(:customer, organization:, timezone: "UTC") }
    let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 2, 1)) }
    let(:metric) { create(:sum_billable_metric, :recurring, organization:, field_name: "quantity") }
    let(:product) { create(:product, :metered, organization:, billable_metric: metric) }
    let(:rate_card) { create(:rate_card, organization:, product:, currency: "USD", proration: true) }
    let(:rate) do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 1), rate_model: "standard",
        rate_properties: {"amount" => "1"})
    end
    let(:cursor) { Time.utc(2026, 3, 1) }
    let(:billing_timezone) { "UTC" }
    let(:contract_rate_card) do
      create(:contract_rate_card, organization:, contract:, rate_card:, billing_scope:, next_billing_at: cursor,
        billing_timezone:, effective_date: Date.new(2026, 2, 1), billing_anchor_date: Date.new(2026, 2, 1))
    end
    let(:operation) do
      create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card:,
        action_type: "close_metered_arrears", billing_at: cursor, target_cycle_started_at: Time.utc(2026, 2, 1))
    end

    before do
      # Feb 10 10:00Z is still Feb 10 in UTC, but Feb 10 19:00 in Tokyo
      create(:event, organization:, customer:, external_subscription_id: contract.external_id, code: metric.code,
        timestamp: Time.utc(2026, 2, 10, 10), properties: {quantity: 28})
      # The February coverage was planned in UTC, then the customer moved east
      customer.update!(timezone: "Asia/Tokyo")
    end

    it "prorates the usage on the card's days" do
      # 28 units over the 19 UTC days Feb 10..Feb 28 of the 28-day February coverage, at 100 cents
      expect(result.invoices.sole.fees.sole.amount_cents).to eq(28 * 19 / 28 * 100)
      # The saved half-open coverage keeps the UTC month
      expect(operation.reload.segments.sole).to have_attributes(started_at: Time.utc(2026, 2, 1), ended_at: Time.utc(2026, 3, 1))
    end

    context "with a legacy card" do
      let(:billing_timezone) { nil }

      it "prorates on the customer's current days" do
        # 28 units over the 20 Tokyo days Feb 10..Mar 1 (the coverage ends Mar 1 09:00 in Tokyo) out of 28
        expect(result.invoices.sole.fees.sole.amount_cents).to eq(28 * 20 / 28 * 100)
      end
    end
  end

  context "with recurring metered advance" do
    let(:cursor) { Time.utc(2026, 1, 1) }
    let(:metric) { create(:sum_billable_metric, organization:, recurring: true, field_name: "quantity") }
    let(:product) { create(:product, :metered, organization:, billable_metric: metric) }
    let(:rate_card) { create(:rate_card, :advance, organization:, product:, currency: "USD", display_on_invoice: true) }

    it "records a no-output renewal and advances" do
      expect(result.invoices).to be_empty
      expect(contract_rate_card.billing_operations.sole).to have_attributes(action_type: "renew_recurring_metered_advance", processed_at: timestamp)
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 2, 1))
    end
  end

  context "with recurring aggregation snapshots" do
    let(:customer) { create(:customer, organization:, timezone: "UTC") }
    let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 2, 1)) }
    let(:metric) { create(:sum_billable_metric, :recurring, organization:, field_name: "quantity") }
    let(:product) { create(:product, :metered, organization:, billable_metric: metric) }
    let(:rate_card) { create(:rate_card, organization:, product:, currency: "USD") }
    let(:cursor) { Time.utc(2026, 3, 1) }
    let(:contract_rate_card) do
      create(:contract_rate_card, organization:, contract:, rate_card:, billing_scope:, next_billing_at: cursor,
        effective_date: Date.new(2026, 2, 1), billing_anchor_date: Date.new(2026, 2, 1))
    end
    let(:rate) do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 1), rate_model: "standard", rate_properties: {"amount" => "10"})
    end
    let(:schedule) { Billing::RateCards::BuildScheduleService.call!(contract_rate_card:).schedule }
    let(:planned_operation) do
      BillingOperations::Schedule::BuildPlannedOperation.call!(schedule:, at: Time.utc(2026, 2, 1)).planned_operation
    end
    let(:operation) do
      create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card:, action_type: "close_metered_arrears",
        billing_at: planned_operation.billing_at, target_cycle_started_at: planned_operation.cycle_started_at)
    end
    let(:snapshots) { ContractRecurringAggregationSnapshot.where(contract:, product:).order(:to_datetime) }

    def create_usage(quantity, timestamp)
      # Ingested well before the watermark, so the closing snapshot counts it
      create(:event, organization:, customer:, external_subscription_id: contract.external_id, code: metric.code,
        timestamp:, created_at: Time.utc(2026, 1, 1), properties: {quantity:})
    end

    before do
      rate
      create_usage(3, Time.utc(2026, 1, 20))
      create_usage(2, Time.utc(2026, 2, 10))
    end

    it "persists the cumulative units at the close of the period" do
      operation

      invoice = described_class.call!(customer:, timestamp: Time.utc(2026, 3, 1)).invoices.sole

      expect(invoice.fees.sole.units).to eq(5) # 3 from January + 2 from February, recurring
      expect(snapshots.sole).to have_attributes(
        to_datetime: BillingSegment.inclusive_end(Time.utc(2026, 3, 1)), units: 5, events_count: 2, priced_product_filter_ids: []
      )
    end

    context "with a rate change inside the cycle" do
      # Created with the first rate, before the operation is planned from the schedule
      let(:rate) do
        super().tap do
          create(:rate_card_rate, organization:, rate_card:, code: "after-midcycle", effective_from: Time.utc(2026, 2, 15),
            rate_model: "standard", rate_properties: {"amount" => "20"})
        end
      end

      before { create_usage(5, Time.utc(2026, 2, 20)) }

      it "persists a snapshot at the end of each slice in the cycle-end close" do
        operation

        invoice = described_class.call!(customer:, timestamp: Time.utc(2026, 3, 1)).invoices.sole
        expect(invoice.fees.map { [it.units, it.amount_cents] }).to contain_exactly(
          [5, 5 * 10_00], # 3 + 2 up to the rate change, at $10
          [10, 10 * 20_00] # 5 + 5 from 20 Feb, at $20
        )
        expect(snapshots.pluck(:to_datetime, :units, :events_count)).to eq([
          [BillingSegment.inclusive_end(Time.utc(2026, 2, 15)), 5, 2],
          [BillingSegment.inclusive_end(Time.utc(2026, 3, 1)), 10, 3]
        ])
      end

      context "with segment billing" do
        let(:billing_scope) { "segment" }
        let(:cursor) { Time.utc(2026, 2, 15) }

        it "persists a snapshot at the end of each slice, each billed on its own date" do
          operation

          first = described_class.call!(customer:, timestamp: Time.utc(2026, 2, 15)).invoices.sole
          expect(first.fees.sole.units).to eq(5) # 3 + 2 up to the rate change
          expect(snapshots.pluck(:to_datetime, :units)).to eq([[BillingSegment.inclusive_end(Time.utc(2026, 2, 15)), 5]])

          BillingOperations::ScheduleService.call!(customer:, timestamp: Time.utc(2026, 3, 1))
          second = described_class.call!(customer:, timestamp: Time.utc(2026, 3, 1)).invoices.sole
          expect(second.fees.sole.units).to eq(10) # 5 + 5 from 20 Feb
          expect(snapshots.pluck(:to_datetime, :units, :events_count)).to eq([
            [BillingSegment.inclusive_end(Time.utc(2026, 2, 15)), 5, 2],
            [BillingSegment.inclusive_end(Time.utc(2026, 3, 1)), 10, 3]
          ])
        end
      end
    end

    context "with a grace period" do
      let(:customer) { create(:customer, organization:, timezone: "UTC", invoice_grace_period: 3) }

      it "rewrites the snapshot of the period when the draft is refreshed" do
        operation
        invoice = described_class.call!(customer:, timestamp: Time.utc(2026, 3, 1)).invoices.sole
        expect(invoice).to be_draft
        create_usage(4, Time.utc(2026, 2, 25))

        Invoices::RefreshDraftService.call!(invoice:)

        expect(invoice.reload.fees.sole.units).to eq(9) # 5 + 4 added before the refresh
        expect(snapshots.sole).to have_attributes(to_datetime: BillingSegment.inclusive_end(Time.utc(2026, 3, 1)), units: 9)
      end
    end

    context "when the invoice fails after the fees" do
      before do
        allow(Invoices::ApplyInvoiceCustomSectionsService).to receive(:call!).and_raise("custom sections failed")
      end

      it "rolls the snapshot back with the operation" do
        operation

        expect { described_class.call!(customer:, timestamp: Time.utc(2026, 3, 1)) }
          .to raise_error(RuntimeError, "custom sections failed")
        expect(operation.reload.processed_at).to be_nil
        expect(snapshots).to be_empty
      end
    end

    context "when the close prices no fee" do
      before { Event.where(organization:).delete_all }

      it "completes the operation without an invoice or a snapshot" do
        operation

        expect(described_class.call!(customer:, timestamp: Time.utc(2026, 3, 1)).invoices).to be_empty
        expect(operation.reload.processed_at).to eq(Time.utc(2026, 3, 1))
        expect(snapshots).to be_empty
      end
    end

    context "with a terminated contract" do
      let(:contract) do
        create(:contract, organization:, customer:, started_at: Time.utc(2026, 2, 1), status: :terminated, terminated_at: Time.utc(2026, 2, 28))
      end
      let(:other_contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 2, 1)) }
      let(:other_contract_snapshot) { create(:contract_recurring_aggregation_snapshot, organization:, contract: other_contract, product:) }

      before do
        # The January close, which the February one starts from
        create(:contract_recurring_aggregation_snapshot, organization:, contract:, product:,
          to_datetime: BillingSegment.inclusive_end(Time.utc(2026, 2, 1)), units: 3, events_count: 1)
        other_contract_snapshot
      end

      it "bills its last close without a snapshot and deletes the earlier ones" do
        operation

        invoice = described_class.call!(customer:, timestamp: Time.utc(2026, 3, 1)).invoices.sole

        expect(invoice).to be_finalized
        expect(invoice.fees.sole.units).to eq(5) # 3 from January + 2 from February, recurring
        expect(ContractRecurringAggregationSnapshot.all).to eq([other_contract_snapshot])
      end

      context "when an earlier run left its last invoice generating" do
        let(:generating_invoice) { create(:invoice, organization:, customer:, invoice_type: :contract, status: :generating) }

        before do
          contract_rate_card.update!(next_billing_at: nil)
          operation.update!(processed_at: Time.utc(2026, 3, 1), invoice: generating_invoice)
        end

        it "deletes the snapshots once the retry finalizes it" do
          described_class.call!(customer:, timestamp: Time.utc(2026, 3, 1, 1))

          expect(generating_invoice.reload).to be_finalized
          expect(ContractRecurringAggregationSnapshot.all).to eq([other_contract_snapshot])
        end
      end

      context "with a period closed late, before the final close" do
        let(:contract) do
          create(:contract, organization:, customer:, started_at: Time.utc(2026, 2, 1), status: :terminated, terminated_at: Time.utc(2026, 3, 15))
        end
        let(:final_operation) do
          create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card:, action_type: "close_metered_arrears",
            billing_at: Time.utc(2026, 3, 15), target_cycle_started_at: Time.utc(2026, 3, 1))
        end

        it "writes the snapshot of that period and keeps them for the final close" do
          operation
          final_operation

          described_class.call!(customer:, timestamp: Time.utc(2026, 3, 1))

          expect(snapshots.pluck(:to_datetime)).to eq([
            BillingSegment.inclusive_end(Time.utc(2026, 2, 1)),
            BillingSegment.inclusive_end(Time.utc(2026, 3, 1))
          ])
        end
      end

      context "with a grace period" do
        let(:customer) { create(:customer, organization:, timezone: "UTC", invoice_grace_period: 3) }

        it "keeps the snapshots for the draft, and deletes them once it is finalized" do
          operation

          invoice = described_class.call!(customer:, timestamp: Time.utc(2026, 3, 1)).invoices.sole

          expect(invoice).to be_draft
          expect(snapshots.count).to eq(1) # the earlier one: the final close writes none

          perform_enqueued_jobs(only: RecurringAggregationSnapshots::DeleteInvoiceTerminatedContractsJob) do
            Invoices::RefreshDraftAndFinalizeService.call!(invoice:)
          end

          expect(invoice.reload).to be_finalized
          expect(ContractRecurringAggregationSnapshot.all).to eq([other_contract_snapshot])
        end
      end
    end

    context "with an advance rate card" do
      let(:rate_card) { create(:rate_card, :advance, organization:, product:, currency: "USD", display_on_invoice: true) }
      let(:operation) do
        create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card:, action_type: "renew_recurring_metered_advance",
          billing_at: Time.utc(2026, 2, 1), target_cycle_started_at: Time.utc(2026, 2, 1))
      end

      it "bills the renewal without persisting a snapshot" do
        operation

        invoice = described_class.call!(customer:, timestamp: Time.utc(2026, 2, 1)).invoices.sole

        expect(invoice.fees.sole.units).to eq(3) # only January, up to the segment start
        expect(snapshots).to be_empty
      end
    end
  end

  context "with paid advance fees to regroup" do
    let(:succeeded_at) { Time.utc(2026, 1, 10) }
    let(:metric) { create(:billable_metric, organization:) }
    let(:product) { create(:product, :metered, organization:, billable_metric: metric) }
    let(:rate_card) do
      create(:rate_card, :advance, organization:, product:, currency: "USD", display_on_invoice: false, regroup_paid_fees: :invoice)
    end
    let(:paid_fee) do
      billing_segment = BillingOperations::ResolveSegmentsService.call!(operation:).billing_segments.sole
      metered_item = Fees::ChargeService::MeteredItem.from_billing_segment(billing_segment:)
      create(:fee, :succeeded, invoice: nil, subscription: nil, organization:, billing_entity: customer.billing_entity,
        contract:, contract_rate_card:, rate_card_rate: rate, invoiceable: product, fee_type: :product,
        amount_currency: "USD", amount_cents: 500, pay_in_advance: true, succeeded_at:,
        properties: metered_item.filtered_for_charge_boundaries)
    end

    before { paid_fee }

    it "attaches the paid fee without charging again" do
      expect(result.invoices.sole.fees).to eq([paid_fee])
      expect(result.invoices.sole.issuing_date).to eq(Date.new(2026, 2, 1))
      expect(contract_rate_card.billing_operations.sole.invoice_id).to eq(paid_fee.reload.invoice_id)
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 3, 1))
      expect(described_class.call!(customer:, timestamp:).invoices).to be_empty
    end

    context "when a payment succeeds on the next customer day before periodic processing" do
      let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }
      let(:customer) { create(:customer, organization:, timezone: "Asia/Tokyo", payment_term: {term_type: "net", days: 3}) }
      let(:payment_at) { Time.utc(2026, 2, 1, 15) } # Midnight on February 2 in Tokyo.
      let(:timestamp) { Time.utc(2026, 2, 4) }
      let(:paid_fee) do
        create(:product_fee, organization:, billing_entity: customer.billing_entity, contract:, contract_rate_card:,
          rate_card_rate: rate, invoiceable: product, subscription: nil, invoice: nil, pay_in_advance: true, payment_status: :pending,
          properties: {"charges_from_datetime" => target_cycle_started_at.iso8601(6),
                       "charges_to_datetime" => BillingSegment.inclusive_end(cursor).iso8601(6)})
      end

      before do
        travel_to(payment_at) { Fees::UpdateService.call!(fee: paid_fee, params: {payment_status: "succeeded"}) }
      end

      it "leaves the payment for recovery and dates its invoice from the payment" do
        travel_to(timestamp) do
          expect(result.invoices).to be_empty
          expect(operation.reload).to have_attributes(billing_at: cursor, invoice_id: nil, processed_at: timestamp)
          recovery = described_class.call!(customer:, timestamp:).invoices.sole
          expect(recovery).to have_attributes(
            issuing_date: Date.new(2026, 2, 2),
            expected_finalization_date: Date.new(2026, 2, 2),
            payment_due_date: Date.new(2026, 2, 5)
          )
          expect(recovery.fees).to eq([paid_fee])
        end
      end
    end

    context "when payment commits after the worker takes its timestamp but before it acquires the lock" do
      let(:succeeded_at) { timestamp + 1.minute }

      it "does not extend the periodic cutoff to the worker's processing time" do
        travel_to(succeeded_at) do
          expect(result.invoices).to be_empty
          expect(customer.invoices).to be_empty
          expect(operation.reload).to have_attributes(invoice_id: nil, processed_at: timestamp)
          expect(paid_fee.reload.invoice_id).to be_nil
        end
      end
    end

    context "when consolidated regroups have different cutoffs on the same day" do
      let(:consolidate_invoice) { true }
      let(:timestamp) { cursor + 2.hours }
      let(:other_contract) { create(:contract, organization:, customer:, started_at: contract.started_at, consolidate_invoice:) }
      let(:other_card) do
        create(:contract_rate_card, organization:, contract: other_contract, rate_card:, next_billing_at: timestamp,
          effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1))
      end
      let(:other_fee) do
        create(:product_fee, organization:, billing_entity: customer.billing_entity, contract: other_contract,
          contract_rate_card: other_card, rate_card_rate: rate, invoiceable: product, subscription: nil, invoice: nil,
          pay_in_advance: true, payment_status: :succeeded, succeeded_at: cursor + 1.hour, properties: paid_fee.properties)
      end
      let(:other_operation) do
        create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: other_card,
          action_type: "regroup_paid_fees", billing_at: timestamp, target_cycle_started_at:)
      end
      let(:empty_card) do
        empty_contract = create(:contract, organization:, customer:, started_at: contract.started_at, consolidate_invoice:)
        create(:contract_rate_card, organization:, contract: empty_contract, rate_card:, next_billing_at: timestamp,
          effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1))
      end
      let(:empty_operation) do
        create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: empty_card,
          action_type: "regroup_paid_fees", billing_at: timestamp, target_cycle_started_at:)
      end

      before do
        other_operation
        other_fee
        empty_operation
      end

      it "uses each cutoff and links only operations with attached fees" do
        eligibility_commands = capture_sql { result }.grep(/charges_from_datetime/).map { it.split.first }

        invoice = result.invoices.sole
        expect(eligibility_commands).to eq(["UPDATE"])
        expect(invoice.fees).to match_array([paid_fee, other_fee])
        expect(invoice.billing_operations).to match_array([operation, other_operation])
        expect(empty_operation.reload).to have_attributes(invoice_id: nil, processed_at: timestamp)
      end
    end

    context "with a persisted late-payment recovery" do
      let(:payment_at) { Time.utc(2026, 2, 2, 0, 0, 0, 123_456) }
      let(:timestamp) { payment_at + 1.hour }
      let(:shortened_end) { target_cycle_started_at + 2.weeks }
      let(:original_entity) { create(:billing_entity, organization:) }
      let(:recovery_attributes) do
        {organization:, customer:, contract_rate_card:, action_type: "regroup_paid_fees", reason: :late_payment,
         billing_at: payment_at, target_cycle_started_at:, coverage_ended_at: shortened_end}
      end
      let(:operation) { create(:billing_operation, **recovery_attributes) }
      let(:fee_attributes) do
        {organization:, billing_entity: original_entity, contract:, contract_rate_card:, rate_card_rate: rate,
         invoiceable: product, subscription: nil, invoice: nil, pay_in_advance: true, amount_currency: "USD",
         succeeded_at: payment_at, properties: {
           "charges_from_datetime" => target_cycle_started_at.getlocal("-05:00").iso8601(6),
           "charges_to_datetime" => BillingSegment.inclusive_end(cursor).iso8601(6)
         }}
      end
      let(:paid_fee) { create(:product_fee, :succeeded, **fee_attributes) }
      let(:regular_fee) do
        create(:product_fee, :succeeded, **fee_attributes, succeeded_at: target_cycle_started_at + 1.day,
          properties: {"charges_from_datetime" => target_cycle_started_at.iso8601(6),
                       "charges_to_datetime" => BillingSegment.inclusive_end(shortened_end).iso8601(6)})
      end
      let(:other_window_fee) do
        create(:product_fee, :succeeded, **fee_attributes,
          properties: fee_attributes[:properties].merge("charges_from_datetime" => (target_cycle_started_at + 1.day).iso8601(6)))
      end

      before do
        create(:billing_operation_segment, billing_operation: operation, rate_card_rate: rate)
        regular_fee
        other_window_fee
      end

      it "recovers only the exact payment from its original issuer without moving the periodic clock" do
        invoice = result.invoices.sole
        expect(invoice).to have_attributes(billing_entity: original_entity, issuing_date: Date.new(2026, 2, 2),
          invoice_type: "advance_charges", payment_status: "succeeded", status: "finalized")
        expect(invoice.fees).to eq([paid_fee])
        expect(regular_fee.reload.invoice_id).to be_nil
        expect(other_window_fee.reload.invoice_id).to be_nil
        expect(operation.reload).to have_attributes(invoice_id: invoice.id, processed_at: timestamp)
        expect(contract_rate_card.reload.next_billing_at).to eq(cursor)
        expect(described_class.call!(customer:, timestamp:).invoices).to be_empty
        expect(customer.invoices).to eq([invoice])
      end

      context "when another recovery already invoiced the matching fee" do
        let(:invoice) do
          create(:invoice, organization:, customer:, billing_entity: original_entity, currency: "USD",
            invoice_type: :advance_charges, status: :finalized, payment_status: :succeeded)
        end
        let(:paid_fee) { create(:product_fee, :succeeded, **fee_attributes, invoice:) }

        it "completes without an invoice or a change to the periodic clock" do
          expect(result.invoices).to be_empty
          expect(operation.reload).to have_attributes(processed_at: timestamp, invoice_id: nil)
          expect(contract_rate_card.reload.next_billing_at).to eq(cursor)
          expect(described_class.call!(customer:, timestamp:).invoices).to be_empty
          expect(customer.invoices).to eq([invoice])
          expect(paid_fee.reload.invoice_id).to eq(invoice.id)
        end
      end

      context "with a periodic regroup in the same consolidation group" do
        let(:consolidate_invoice) { true }
        let(:periodic_contract) { create(:contract, organization:, customer:, started_at: contract.started_at, consolidate_invoice:) }
        let(:periodic_card) do
          create(:contract_rate_card, organization:, contract: periodic_contract, rate_card:, next_billing_at: payment_at,
            effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1))
        end
        let(:periodic_operation) do
          create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: periodic_card,
            action_type: "regroup_paid_fees", reason: :periodic_continuation, billing_at: payment_at, target_cycle_started_at:)
        end
        let(:periodic_fee) do
          create(:product_fee, :succeeded, **fee_attributes, contract: periodic_contract, contract_rate_card: periodic_card,
            billing_entity: customer.billing_entity, succeeded_at: regular_fee.succeeded_at,
            properties: fee_attributes[:properties].merge("charges_from_datetime" => target_cycle_started_at.iso8601(6)))
        end

        before do
          periodic_operation
          periodic_fee
        end

        it "invoices the recovery and periodic regroup separately" do
          expect(result.invoices.map { [it.billing_entity, it.fees.to_a] })
            .to match_array([[original_entity, [paid_fee]], [customer.billing_entity, [periodic_fee]]])
          expect(operation.reload.invoice_id).not_to eq(periodic_operation.reload.invoice_id)
        end
      end

      context "with simultaneous payments from different issuers" do
        let(:second_operation) { create(:billing_operation, **recovery_attributes) }
        let(:other_issuer_fee) { create(:product_fee, :succeeded, **fee_attributes, billing_entity: customer.billing_entity) }

        before do
          create(:billing_operation_segment, billing_operation: second_operation, rate_card_rate: rate)
          other_issuer_fee
          contract.update!(purchase_order_number: "PO-2")
        end

        it "uses each fee's original issuer and the contract's current purchase order" do
          first_invoice = result.invoices.sole
          expect(result.has_more_operations).to be(true)
          second_invoice = described_class.call!(customer:, timestamp:).invoices.sole

          expect([first_invoice, second_invoice].map { [it.billing_entity, it.fees.to_a] })
            .to match_array([[original_entity, [paid_fee]], [customer.billing_entity, [other_issuer_fee]]])
          expect([first_invoice, second_invoice]).to all(have_attributes(purchase_order_number: "PO-2"))
          expect([operation.reload.invoice_id, second_operation.reload.invoice_id]).to match_array([first_invoice.id, second_invoice.id])
        end
      end
    end

    context "when the card captured another timezone than the customer's current one" do
      let(:contract_rate_card) do
        create(:contract_rate_card, organization:, contract:, rate_card:, billing_scope:, units: 1, next_billing_at: cursor,
          billing_timezone: "UTC", effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1))
      end

      before do
        customer.update!(timezone: "Asia/Tokyo")
        allow(Fees::AdvanceChargesService).to receive(:call!).and_call_original
      end

      it "regroups the paid fee with a context on the card timezone" do
        expect(result.invoices.sole.fees).to eq([paid_fee])
        expect(Fees::AdvanceChargesService).to have_received(:call!)
          .with(hash_including(billing_contexts: [have_attributes(contract:, timezone: "UTC")]))
      end
    end

    context "with connections" do
      let(:gocardless) { create(:gocardless_customer, customer:, organization:, is_default: true) }
      let(:xero) { create(:xero_customer, customer:, organization:, is_default: true) }

      before do
        gocardless
        xero
      end

      context "when the multi_connection flag is enabled" do
        before { organization.enable_feature_flag!(:multi_connection) }

        it "snapshots the customer default connections on the advance charges invoice" do
          invoice = result.invoices.sole

          expect(invoice).to be_advance_charges
          expect(invoice.invoice_connections).to match_array([
            have_attributes(category: "payment", payment_provider_customer_id: gocardless.id, integration_customer_id: nil),
            have_attributes(category: "accounting", payment_provider_customer_id: nil, integration_customer_id: xero.id)
          ])
        end

        context "when the contract overrides the customer default connections" do
          let(:moneyhash) { create(:moneyhash_customer, customer:, organization:) }

          before do
            create(:billing_object_connection, owner: contract, organization:, category: :payment,
              behavior: :specific, payment_provider_customer: moneyhash)
            create(:billing_object_connection, owner: contract, organization:, category: :accounting, behavior: :skip)
          end

          it "snapshots the pinned connection and leaves out the skipped category" do
            expect(result.invoices.sole.invoice_connections).to match_array([
              have_attributes(category: "payment", payment_provider_customer_id: moneyhash.id, integration_customer_id: nil)
            ])
          end
        end
      end

      context "when the multi_connection flag is disabled" do
        it "snapshots no connection" do
          expect(result.invoices.sole.invoice_connections).to be_empty
        end

        context "when the contract overrides the customer default connections" do
          before do
            create(:billing_object_connection, owner: contract, organization:, category: :payment,
              behavior: :specific, payment_provider_customer: create(:moneyhash_customer, customer:, organization:))
            create(:billing_object_connection, owner: contract, organization:, category: :accounting, behavior: :skip)
          end

          it "snapshots no connection" do
            expect(result).to be_success
            expect(result.invoices.sole.invoice_connections).to be_empty
          end
        end
      end
    end

    context "when cycle billing spans two rates" do
      let(:second_rate) do
        create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 15),
          rate_properties: {"amount" => "2"})
      end
      let(:operation) do
        second_rate
        super()
      end
      let(:paid_fees) do
        BillingOperations::ResolveSegmentsService.call!(operation:).billing_segments.each_with_index.map do |segment, index|
          metered_item = Fees::ChargeService::MeteredItem.from_billing_segment(billing_segment: segment)
          create(:fee, :succeeded, invoice: nil, subscription: nil, organization:, billing_entity: customer.billing_entity,
            contract:, contract_rate_card:, rate_card_rate: segment.rate_card_rate, invoiceable: product, fee_type: :product,
            amount_currency: "USD", amount_cents: (index + 1) * 500, taxes_amount_cents: 0, pay_in_advance: true,
            succeeded_at: segment.started_at + 1.day, properties: metered_item.filtered_for_charge_boundaries)
        end
      end
      let(:paid_fee) { paid_fees.first }
      let(:unpaid_fee) do
        create(:fee, invoice: nil, subscription: nil, organization:, billing_entity: customer.billing_entity,
          contract:, contract_rate_card:, rate_card_rate: second_rate, invoiceable: product, fee_type: :product,
          amount_currency: "USD", amount_cents: 700, pay_in_advance: true, payment_status: :pending,
          properties: paid_fees.last.properties)
      end

      before { unpaid_fee }

      it "regroups both paid segments on one invoice without duplicating fees or including an unpaid fee" do
        expect { result }.not_to change(Fee, :count)

        invoice = result.invoices.sole
        expect(invoice).to have_attributes(total_amount_cents: 500 + 1000, payment_status: "succeeded")
        expect(invoice.fees).to match_array(paid_fees)
        expect(invoice.fees.pluck(:rate_card_rate_id)).to match_array([rate.id, second_rate.id])
        expect(unpaid_fee.reload.invoice_id).to be_nil
        expect(operation.reload).to have_attributes(invoice_id: invoice.id, processed_at: timestamp)
        expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 3, 1))
        expect(described_class.call!(customer:, timestamp:).invoices).to be_empty
        expect(invoice.reload.fees).to match_array(paid_fees)
      end
    end
  end

  context "with a due contract wallet credit allocation" do
    let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
    let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
    let(:next_grant_at) { Time.utc(2026, 2, 1) }
    let(:credit_allocation) do
      create(:catalog_wallet_credit_allocation, catalog_wallet:, organization:, product:, credit_amount_cents: 10_000,
        next_grant_at:)
    end

    before do
      credit_allocation
      allow(CatalogWallets::SettleDueGrantsService).to receive(:call).and_call_original
      allow(BillingOperations::ComputeInvoiceService).to receive(:call!).and_call_original
    end

    it "settles the due grant before the first invoice batch" do
      expect(result).to be_success
      expect(CatalogWallets::SettleDueGrantsService).to have_received(:call).with(catalog_wallet:, timestamp:).ordered
      expect(BillingOperations::ComputeInvoiceService).to have_received(:call!).ordered
      expect(CatalogWalletTransaction.where(catalog_wallet:).sole).to have_attributes(
        allocation_type: "billing_cycle",
        status: "settled",
        credit_allocation:,
        source_cycle_started_at: Time.utc(2026, 2, 1),
        credit_amount_cents: 10_000
      )
      expect(catalog_wallet.reload.balance_cents).to eq(10_000)
      expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 3, 1))
      expect(result.invoices.sole.total_amount_cents).to eq(3_100)
      expect(operation.reload).to have_attributes(processed_at: timestamp, invoice_id: result.invoices.sole.id)
    end

    context "with a discarded wallet" do
      let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:, deleted_at: 1.day.ago) }

      it "grants nothing" do
        expect(result).to be_success
        expect(CatalogWallets::SettleDueGrantsService).not_to have_received(:call)
        expect(CatalogWalletTransaction.where(catalog_wallet:)).to be_empty
        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 2, 1))
        expect(result.invoices.sole.total_amount_cents).to eq(3_100)
      end
    end

    context "with a credit allocation due one second after the run" do
      let(:next_grant_at) { Time.utc(2026, 2, 1, 0, 0, 1) }

      it "grants nothing" do
        expect(result).to be_success
        expect(CatalogWallets::SettleDueGrantsService).not_to have_received(:call)
        expect(CatalogWalletTransaction.where(catalog_wallet:)).to be_empty
        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 2, 1, 0, 0, 1))
        expect(result.invoices.sole.total_amount_cents).to eq(3_100)
      end
    end

    context "with another customer's wallet" do
      let(:other_customer) { create(:customer, organization:, timezone: "UTC") }
      let(:other_contract) { create(:contract, organization:, customer: other_customer, started_at: Time.utc(2026, 1, 1)) }
      let(:other_contract_rate_card) do
        create(:contract_rate_card, organization:, contract: other_contract, rate_card:, units: 1,
          effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1))
      end
      let(:other_catalog_wallet) do
        create(:catalog_wallet, organization:, customer: other_customer, contract: other_contract)
      end
      let(:other_credit_allocation) do
        create(:catalog_wallet_credit_allocation, catalog_wallet: other_catalog_wallet, organization:, product:,
          credit_amount_cents: 10_000, next_grant_at: Time.utc(2026, 2, 1))
      end

      before do
        other_contract_rate_card
        other_credit_allocation
      end

      it "grants only the processed customer's wallet" do
        expect(result).to be_success
        expect(CatalogWalletTransaction.where(catalog_wallet: other_catalog_wallet)).to be_empty
        expect(other_credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 2, 1))
        expect(CatalogWalletTransaction.where(catalog_wallet:).sole.source_cycle_started_at).to eq(Time.utc(2026, 2, 1))
      end
    end

    context "with two due wallets of the customer, the first one failing" do
      let(:catalog_wallet) do
        create(:catalog_wallet, id: "00000000-0000-0000-0000-000000000001", organization:, customer:, contract:)
      end
      let(:second_wallet) do
        create(:catalog_wallet, id: "00000000-0000-0000-0000-000000000002", organization:, customer:, contract:)
      end
      let(:second_credit_allocation) do
        create(:catalog_wallet_credit_allocation, catalog_wallet: second_wallet, organization:, product:,
          credit_amount_cents: 5_000, next_grant_at: Time.utc(2026, 2, 1))
      end
      let(:first_failure) { BaseService::Result.new.lock_acquisition_failure!(message: "first wallet locked") }

      before do
        second_credit_allocation
        allow(CatalogWallets::SettleDueGrantsService).to receive(:call)
          .with(catalog_wallet:, timestamp:).and_return(first_failure)
      end

      it "settles the second wallet, bills, then fails with the first error" do
        expect(result).not_to be_success
        expect(result.error).to be(first_failure.error)
        expect(CatalogWalletTransaction.where(catalog_wallet:)).to be_empty
        expect(CatalogWalletTransaction.where(catalog_wallet: second_wallet).sole).to have_attributes(
          allocation_type: "billing_cycle", status: "settled", credit_amount_cents: 5_000,
          source_cycle_started_at: Time.utc(2026, 2, 1)
        )
        expect(customer.invoices.sole.total_amount_cents).to eq(3_100)
        expect(operation.reload).to have_attributes(processed_at: timestamp, invoice_id: customer.invoices.sole.id)
      end

      context "with the second one failing too" do
        let(:second_failure) do
          BaseService::Result.new.single_validation_failure!(field: :base, error_code: "second_wallet_invalid")
        end

        before do
          allow(CatalogWallets::SettleDueGrantsService).to receive(:call)
            .with(catalog_wallet: second_wallet, timestamp:).and_return(second_failure)
        end

        it "bills then fails with the first error" do
          expect(result).not_to be_success
          expect(result.error).to be(first_failure.error)
          expect(CatalogWallets::SettleDueGrantsService).to have_received(:call)
            .with(catalog_wallet: second_wallet, timestamp:)
          expect(customer.invoices.sole.total_amount_cents).to eq(3_100)
          expect(operation.reload).to have_attributes(processed_at: timestamp, invoice_id: customer.invoices.sole.id)
        end
      end
    end

    context "when the settle and an invoice batch both fail" do
      let(:settle_failure) { BaseService::Result.new.lock_acquisition_failure!(message: "wallet locked") }
      let(:batch_failure) { BaseService::Result.new.single_validation_failure!(field: :base, error_code: "cannot_bill") }
      let(:batch_error) { BaseService::FailedResult.new(batch_failure, "cannot bill") }

      before do
        allow(CatalogWallets::SettleDueGrantsService).to receive(:call)
          .with(catalog_wallet:, timestamp:).and_return(settle_failure)
        allow(BillingOperations::ComputeInvoiceService).to receive(:call!).and_raise(batch_error)
      end

      it "fails with the batch error" do
        expect(result).not_to be_success
        expect(result.error).to be(batch_error)
      end
    end

    context "with the rate change job of the grant's card still queued" do
      let(:next_grant_at) { Time.utc(2026, 3, 1) }
      let(:timestamp) { Time.utc(2026, 2, 1, 0, 3) }
      let(:grant_product) { create(:product, :fixed, organization:) }
      let(:grant_rate_card) { create(:rate_card, organization:, product: grant_product, billing_timing:, currency: "USD") }
      let(:grant_rate) do
        create(:rate_card_rate, organization:, rate_card: grant_rate_card, effective_from: Time.utc(2026, 3, 1))
      end
      let(:credit_allocation) do
        create(:catalog_wallet_credit_allocation, catalog_wallet:, organization:, product: grant_product,
          credit_amount_cents: 10_000, next_grant_at:)
      end

      before do
        create(:contract_rate_card, organization:, contract:, rate_card: grant_rate_card, units: 1,
          effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1), next_billing_at: Time.utc(2026, 3, 1))
        travel_to(Time.utc(2026, 1, 31, 23, 59)) do
          RateCardRates::UpdateService.call!(rate_card_rate: grant_rate, params: {effective_from: Time.utc(2026, 2, 1)})
        end
      end

      it "bills without the grant, which the next settle after the job grants once" do
        travel_to(timestamp) { expect(result).to be_success }

        expect(CatalogWalletTransaction.where(catalog_wallet:)).to be_empty
        expect(result.invoices.sole.total_amount_cents).to eq(3_100)

        travel_to(Time.utc(2026, 2, 1, 0, 5)) do
          perform_enqueued_jobs(only: RateCardRates::ApplyRateChangeJob)
          perform_enqueued_jobs(only: BillingOperations::ApplyRateChangeJob)
        end
        2.times do
          travel_to(Time.utc(2026, 2, 1, 0, 12)) { CatalogWallets::SettleDueGrantsService.call!(catalog_wallet:) }
        end

        expect(CatalogWalletTransaction.where(catalog_wallet:).pluck(:source_cycle_started_at)).to eq([Time.utc(2026, 2, 1)])
      end
    end

    context "when the customer's wallet lock is held" do
      before { stub_const("Customers::LockService::ACQUIRE_LOCK_TIMEOUT", 0.seconds) }

      around do |test|
        with_advisory_lock("customer-#{customer.id}-catalog_wallet", lock_released_after: 2.seconds) do
          test.run
        end
      end

      it "raises the lock error of the invoice payment without billing" do
        expect { result }.to raise_error(BaseLockService::FailedToAcquireLock)
        expect(CatalogWalletTransaction.where(catalog_wallet:)).to be_empty
        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 2, 1))
        expect(customer.invoices).to be_empty
        expect(operation.reload).to have_attributes(processed_at: nil, invoice_id: nil)
      end
    end

    context "without the catalog_wallets flag" do
      let(:organization) { create(:organization, feature_flags: %w[product_catalog]) }

      it "bills without granting" do
        expect(result).to be_success
        expect(CatalogWallets::SettleDueGrantsService).not_to have_received(:call)
        expect(CatalogWalletTransaction.where(catalog_wallet:)).to be_empty
        expect(credit_allocation.reload.next_grant_at).to eq(Time.utc(2026, 2, 1))
        expect(result.invoices.sole.total_amount_cents).to eq(3_100)
        expect(operation.reload.processed_at).to eq(timestamp)
      end
    end
  end
end
