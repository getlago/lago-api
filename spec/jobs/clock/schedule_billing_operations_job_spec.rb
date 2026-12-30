# frozen_string_literal: true

require "rails_helper"

describe Clock::ScheduleBillingOperationsJob, job: true do
  subject(:perform_job) { described_class.perform_now }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:contract) { create(:contract, organization:, customer:, started_at: 1.month.ago) }
  let(:due_rate_cards) { create_list(:contract_rate_card, 2, organization:, contract:, next_billing_at: 1.minute.ago) }
  let(:future_customer) { create(:customer, organization:) }
  let(:future_contract) { create(:contract, organization:, customer: future_customer, started_at: 1.month.ago) }
  let(:future_rate_card) do
    create(:contract_rate_card, organization:, contract: future_contract, next_billing_at: 1.day.from_now)
  end

  before do
    due_rate_cards.each { create(:rate_card_rate, organization:, rate_card: it.rate_card) }
    create(:rate_card_rate, organization:, rate_card: future_rate_card.rate_card)
  end

  it_behaves_like "a unique job" do
    let(:job_args) { [] }

    before { described_class.unlock! }
    after { described_class.unlock! }
  end

  it "enqueues one scheduling job per customer with due cards" do
    expect { perform_job }.to have_enqueued_job(BillingOperations::ScheduleJob).with(customer.id).exactly(1).times
    expect(BillingOperations::ScheduleJob).not_to have_been_enqueued.with(future_customer.id)
  end

  context "when an organization is pending deletion" do
    let(:closed_organization) { create(:organization, deletion_requested_at: Time.current) }
    let(:closed_customer) { create(:customer, organization: closed_organization) }
    let(:closed_contract) do
      create(:contract, organization: closed_organization, customer: closed_customer, started_at: 1.month.ago,
        status: contract_status, terminated_at: (Time.current if contract_status == :terminated))
    end
    let(:closed_rate_card) do
      create(:contract_rate_card, organization: closed_organization, contract: closed_contract, next_billing_at: 1.minute.ago)
    end

    before do
      create(:rate_card_rate, organization: closed_organization, rate_card: closed_rate_card.rate_card)
      create(:contract_rate_card_term, organization: closed_organization, contract_rate_card: closed_rate_card,
        application_timing: :next_billing_cycle, effective_date: 1.day.ago.to_date, reconcile_at: 1.minute.ago, units: 10)
      create(:billing_operation, organization: closed_organization, customer: closed_customer, contract_rate_card: closed_rate_card,
        billing_at: 1.minute.ago)
    end

    context "with a contract its termination has not reached yet" do
      let(:contract_status) { :active }

      it "leaves its customers to the termination" do
        expect { perform_job }.to have_enqueued_job(BillingOperations::ScheduleJob).with(customer.id).once
        expect(BillingOperations::ScheduleJob).not_to have_been_enqueued.with(closed_customer.id)
      end
    end

    context "with a terminated contract" do
      let(:contract_status) { :terminated }

      it "schedules its customers, whose final coverage is left to bill" do
        expect { perform_job }.to have_enqueued_job(BillingOperations::ScheduleJob).with(customer.id).once
        expect(BillingOperations::ScheduleJob).to have_been_enqueued.with(closed_customer.id).once
      end

      context "when the same customer still has an active contract" do
        before { create(:contract, organization: closed_organization, customer: closed_customer) }

        it "skips the customer until all contracts have ended" do
          expect { perform_job }.not_to have_enqueued_job(BillingOperations::ScheduleJob).with(closed_customer.id)
        end
      end
    end
  end

  context "when a units change is the only due work" do
    let(:billing_at) { 1.minute.ago }
    let(:reason) { :contract_units_change }

    before do
      create(:billing_operation, organization:, customer: future_customer, contract_rate_card: future_rate_card,
        action_type: "reconcile_advance_coverage", reason:, billing_at:)
    end

    it "schedules the customer once" do
      expect { perform_job }.to have_enqueued_job(BillingOperations::ScheduleJob).with(future_customer.id).once
    end

    context "when only a replacement is due on a terminated contract" do
      let(:reason) { :contract_termination }

      before { future_contract.update!(status: :terminated, terminated_at: Time.current) }

      it { expect { perform_job }.to have_enqueued_job(BillingOperations::ScheduleJob).with(future_customer.id).once }
    end

    context "when the change is in the future" do
      let(:billing_at) { 1.minute.from_now }

      it { expect { perform_job }.not_to have_enqueued_job(BillingOperations::ScheduleJob).with(future_customer.id) }
    end

    context "when the card is discarded" do
      before { future_rate_card.discard! }

      it { expect { perform_job }.not_to have_enqueued_job(BillingOperations::ScheduleJob).with(future_customer.id) }
    end

    context "when the customer is discarded" do
      before { future_customer.discard! }

      it { expect { perform_job }.not_to have_enqueued_job(BillingOperations::ScheduleJob).with(future_customer.id) }
    end

    context "when the contract is pending" do
      before { future_contract.update!(status: :pending) }

      it { expect { perform_job }.not_to have_enqueued_job(BillingOperations::ScheduleJob).with(future_customer.id) }
    end
  end

  context "when an organization is deactivated" do
    include_context "with self-serve enabled"

    let(:paused_organization) { create(:organization, :deactivated) }
    let(:paused_customer) { create(:customer, organization: paused_organization) }
    let(:paused_contract) { create(:contract, organization: paused_organization, customer: paused_customer, started_at: 1.month.ago) }
    let(:paused_rate_card) do
      create(:contract_rate_card, organization: paused_organization, contract: paused_contract, next_billing_at: 1.minute.ago)
    end

    before do
      create(:rate_card_rate, organization: paused_organization, rate_card: paused_rate_card.rate_card)
      create(:billing_operation, organization: paused_organization, customer: paused_customer, contract_rate_card: paused_rate_card,
        billing_at: 1.minute.ago)
      create(:contract_rate_card_term, organization: paused_organization, contract_rate_card: paused_rate_card,
        application_timing: :next_billing_cycle, effective_date: 1.day.ago.to_date, reconcile_at: 1.minute.ago, units: 10)
    end

    it "leaves its customers unscheduled until it is reactivated" do
      expect { perform_job }.to have_enqueued_job(BillingOperations::ScheduleJob).with(customer.id).once
      expect(BillingOperations::ScheduleJob).not_to have_been_enqueued.with(paused_customer.id)
    end
  end

  context "when due cards and saved work overlap" do
    before do
      create(:billing_operation, organization:, customer:, contract_rate_card: due_rate_cards.first, billing_at: 1.minute.ago)
      create(:billing_operation, organization:, customer: future_customer, contract_rate_card: future_rate_card,
        action_type: "reconcile_advance_coverage", reason: :rate_change, billing_at: 1.minute.ago)
    end

    it "dispatches the customer once and skips deferred rate-change reconciliation" do
      expect { perform_job }.to have_enqueued_job(BillingOperations::ScheduleJob).with(customer.id).once
      expect(BillingOperations::ScheduleJob).not_to have_been_enqueued.with(future_customer.id)
    end
  end
end
