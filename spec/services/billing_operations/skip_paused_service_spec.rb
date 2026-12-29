# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingOperations::SkipPausedService do
  subject(:result) { described_class.call(customer:, paused_from:, paused_until:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, timezone: "UTC") }
  let(:contract) { create(:contract, organization:, customer:, started_at:) }
  let(:started_at) { Time.utc(2026, 1, 1) }
  let(:product) { create(:product, :fixed, organization:) }
  let(:billing_timing) { "arrears" }
  let(:rate_card) { create(:rate_card, organization:, product:, billing_timing:, currency: "USD", proration: true) }
  let(:contract_rate_card) do
    create(:contract_rate_card, organization:, contract:, rate_card:, units: 1, next_billing_at:,
      effective_date: started_at.to_date, billing_anchor_date: started_at.to_date)
  end
  let(:next_billing_at) { Time.utc(2026, 2, 1) }
  let(:paused_from) { Time.utc(2026, 1, 15) }
  let(:paused_until) { Time.utc(2026, 3, 10, 14) }

  before do
    create(:rate_card_rate, organization:, rate_card:, effective_from: started_at, rate_properties: {"amount" => "31"})
    contract_rate_card
  end

  it "completes the operations of the pause without an invoice and moves the clock after it" do
    expect { result }.not_to change(Invoice, :count)

    expect(result).to be_success
    expect(contract_rate_card.billing_operations.order(:billing_at).map { [it.billing_at, it.invoice_id, it.processed_at.present?] })
      .to eq([[Time.utc(2026, 2, 1), nil, true], [Time.utc(2026, 3, 1), nil, true]])
    expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 4, 1))
  end

  it "bills only the full period of the next billing date" do
    result

    travel_to(Time.utc(2026, 4, 1, 1)) do
      BillingOperations::ScheduleService.call!(customer:)
      invoice = BillingOperations::ProcessPendingService.call!(customer:, timestamp: Time.current).invoices.sole

      expect(invoice.fees.sole.amount_cents).to eq(3100)
      expect(invoice.reload.total_amount_cents).to eq(3100)
      expect(contract_rate_card.billing_operations.where.not(invoice_id: nil).sole).to have_attributes(
        coverage_started_at: Time.utc(2026, 3, 1), coverage_ended_at: Time.utc(2026, 4, 1)
      )
    end
  end

  it "changes nothing when it runs again" do
    result
    expect { described_class.call!(customer:, paused_from:, paused_until:) }.not_to change(BillingOperation, :count)
    expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 4, 1))
  end

  context "with a billing date due before the pause" do
    let(:paused_from) { Time.utc(2026, 2, 1, 0, 10) }

    it "still bills it" do
      expect(result).to be_success
      expect(contract_rate_card.billing_operations.pending.sole.billing_at).to eq(Time.utc(2026, 2, 1))
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 2, 1))

      travel_to(paused_until) do
        BillingOperations::ProcessPendingService.call!(customer:, timestamp: Time.current)
        BillingOperations::ScheduleService.call!(customer:)

        expect(contract_rate_card.billing_operations.where.not(invoice_id: nil).sole.billing_at).to eq(Time.utc(2026, 2, 1))
        expect(contract_rate_card.billing_operations.pending).to be_empty
        expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 4, 1))
      end
    end
  end

  context "with a card billed in advance" do
    let(:billing_timing) { "advance" }

    it "skips the renewals of the pause and still bills the one due before" do
      expect(result).to be_success
      expect(contract_rate_card.billing_operations.completed.order(:billing_at).map(&:billing_at))
        .to eq([Time.utc(2026, 2, 1), Time.utc(2026, 3, 1)])
      expect(contract_rate_card.billing_operations.pending.sole.billing_at).to eq(Time.utc(2026, 1, 1))
    end
  end

  context "with an operation that only groups paid fees" do
    let(:regroup) do
      create(:billing_operation, organization:, contract_rate_card:, action_type: "regroup_paid_fees",
        reason: :periodic_continuation, billing_at: Time.utc(2026, 2, 1), target_cycle_started_at: Time.utc(2026, 1, 1))
    end

    before { regroup }

    it "leaves it to be invoiced" do
      expect(result).to be_success
      expect(result.billing_operations).not_to include(regroup)
      expect(regroup.reload.processed_at).to be_nil
    end
  end

  context "with a contract terminated during the pause" do
    let(:snapshot) { create(:contract_recurring_aggregation_snapshot, organization:, contract:) }

    before do
      snapshot
      Contracts::TerminateService.call!(contract:, timestamp: Time.utc(2026, 2, 15))
    end

    it "deletes its aggregation snapshots" do
      expect(result).to be_success
      expect(contract_rate_card.reload.next_billing_at).to be_nil
      expect(ContractRecurringAggregationSnapshot.where(id: snapshot.id)).to be_empty
    end
  end

  context "without a customer" do
    it "fails with not found" do
      expect(described_class.call(customer: nil, paused_from:, paused_until:).error).to be_a(BaseService::NotFoundFailure)
    end
  end
end
