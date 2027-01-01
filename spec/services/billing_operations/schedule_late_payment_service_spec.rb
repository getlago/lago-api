# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingOperations::ScheduleLatePaymentService do
  subject(:result) { described_class.call(fee:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:, timezone: "UTC") }

  let(:started_at) { Time.utc(2026, 1, 1) }
  let(:ended_at) { Time.utc(2026, 2, 1) }
  let(:paid_at) { ended_at + 1.day }
  let(:contract) { create(:contract, organization:, customer:, started_at:) }
  let(:regroup_paid_fees) { :invoice }
  let(:rate_card) do
    create(:rate_card, :advance, organization:, display_on_invoice: false, regroup_paid_fees:)
  end
  let(:rate) { create(:rate_card_rate, organization:, rate_card:, effective_from: started_at) }
  let(:card) do
    create(:contract_rate_card, organization:, contract:, rate_card:, billing_timezone: "UTC",
      effective_date: started_at.to_date, billing_anchor_date: started_at.to_date, next_billing_at: ended_at)
  end
  let(:coverage_start) { started_at.iso8601(6) }
  let(:coverage_end) { BillingSegment.inclusive_end(ended_at).iso8601(6) }
  let(:fee) do
    create(:product_fee, organization:, billing_entity: customer.billing_entity, contract:, contract_rate_card: card,
      rate_card_rate: rate, subscription: nil, invoice: nil, pay_in_advance: true, payment_status: :succeeded, succeeded_at: paid_at,
      properties: {"charges_from_datetime" => coverage_start, "charges_to_datetime" => coverage_end}.compact)
  end

  around { |example| travel_to(paid_at) { example.run } }

  before { fee }

  shared_examples "does not schedule recovery" do
    it "leaves the paid fee standalone" do
      expect { expect(result).to be_success }.not_to have_enqueued_job(BillingOperations::ProcessJob)
      expect(card.billing_operations).to be_empty
      expect(fee.reload.invoice_id).to be_nil
    end
  end

  context "when the card does not regroup paid fees" do
    let(:regroup_paid_fees) { nil }

    it_behaves_like "does not schedule recovery"
  end

  context "when the fee has no coverage start" do
    let(:coverage_start) { nil }

    it_behaves_like "does not schedule recovery"
  end

  context "when the fee has no coverage end" do
    let(:coverage_end) { nil }

    it_behaves_like "does not schedule recovery"
  end

  context "when the fee has a malformed coverage date" do
    let(:coverage_end) { "invalid" }

    it_behaves_like "does not schedule recovery"
  end
end
