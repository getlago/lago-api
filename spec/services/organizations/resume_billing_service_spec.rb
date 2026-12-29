# frozen_string_literal: true

require "rails_helper"

RSpec.describe Organizations::ResumeBillingService do
  subject(:result) { described_class.call(billing_pause:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, timezone: "UTC") }
  let(:billing_pause) do
    create(:organization_billing_pause, organization:, started_at: Time.utc(2026, 1, 15), ended_at: Time.utc(2026, 3, 10, 14))
  end

  before { travel_to(Time.utc(2026, 3, 10, 14, 1)) }

  it "settles the pause, so the billing clocks take the organization again" do
    expect(result).to be_success
    expect(billing_pause.reload.caught_up_at).to eq(Time.current)
    expect(organization.billing_on_hold?).to be(false)
  end

  context "with subscriptions" do
    let(:plan) { create(:plan, organization:, pay_in_advance:, amount_cents: 3100, interval: "monthly") }
    let(:pay_in_advance) { false }
    let(:subscription) do
      create(:subscription, status, :calendar, organization:, customer:, plan:, started_at: Time.utc(2025, 12, 1),
        subscription_at: Time.utc(2025, 12, 1), ending_at:)
    end
    let(:status) { :active }
    let(:ending_at) { Time.utc(2026, 2, 15) }

    before { subscription }

    it "ends the one whose end date passed, on that date and with no final invoice" do
      expect { result }.not_to have_enqueued_job(BillSubscriptionJob)
      expect(subscription.reload).to have_attributes(status: "terminated", terminated_at: ending_at)
      expect(customer.credit_notes).to be_empty
    end

    context "when the customer paid in advance after the end date" do
      let(:pay_in_advance) { true }
      let(:ending_at) { Time.utc(2026, 1, 21) }

      before do
        invoice = create(:invoice, organization:, customer:, status: :finalized, currency: "EUR", fees_amount_cents: 3100, total_amount_cents: 3100)
        create(:fee, subscription:, invoice:, organization:, amount_cents: 3100, precise_amount_cents: 3100, taxes_amount_cents: 0, taxes_precise_amount_cents: 0, taxes_rate: 0)
        create(:invoice_subscription, subscription:, invoice:, recurring: true, invoicing_reason: :subscription_periodic,
          timestamp: Time.utc(2026, 1, 1), from_datetime: Time.utc(2026, 1, 1), to_datetime: Time.utc(2026, 1, 31).end_of_day,
          charges_from_datetime: Time.utc(2025, 12, 1), charges_to_datetime: Time.utc(2025, 12, 31).end_of_day)
      end

      it "credits the unused days" do
        expect { result }.not_to have_enqueued_job(BillSubscriptionJob)
        # 100 cents a day, from January 22 to 31.
        expect(customer.credit_notes.sole.credit_amount_cents).to eq(1000)
      end
    end

    context "when it ends after the reactivation" do
      let(:ending_at) { Time.utc(2026, 3, 20) }

      it "leaves it active" do
        expect(result).to be_success
        expect(subscription.reload).to be_active
      end
    end

    context "when it never started" do
      let(:status) { :pending }

      it "cancels it" do
        expect(result).to be_success
        expect(subscription.reload).to be_canceled
      end
    end
  end

  context "with contracts" do
    let(:contract) { create(:contract, organization:, customer:, status:, started_at:, ended_at:) }
    let(:status) { :active }
    let(:started_at) { Time.utc(2026, 1, 1) }
    let(:ended_at) { nil }
    let(:rate_card) do
      create(:rate_card, organization:, product: create(:product, :fixed, organization:), billing_timing: "arrears", currency: "USD", proration: true)
    end
    let(:contract_rate_card) do
      create(:contract_rate_card, organization:, contract:, rate_card:, units: 1, next_billing_at: started_at + 1.month,
        effective_date: started_at.to_date, billing_anchor_date: started_at.to_date)
    end

    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 1), rate_properties: {"amount" => "31"})
      contract_rate_card
    end

    def run_contract_clocks
      jobs = [Clock::ActivateContractsJob, Clock::ScheduleBillingOperationsJob, Contracts::ActivateJob,
        BillingOperations::ScheduleJob, BillingOperations::ProcessJob]
      perform_enqueued_jobs(only: jobs) do
        Clock::ActivateContractsJob.perform_later
        Clock::ScheduleBillingOperationsJob.perform_later
      end
    end

    it "bills nothing before the pause is settled, then only the next billing date" do
      billing_pause
      run_contract_clocks
      expect(contract_rate_card.billing_operations).to be_empty

      expect(result).to be_success
      run_contract_clocks
      expect(customer.invoices).to be_empty

      travel_to(Time.utc(2026, 4, 1, 1)) { run_contract_clocks }
      expect(customer.invoices.sole.fees.sole.amount_cents).to eq(3100)
    end

    context "when its end date passed during the pause" do
      let(:ended_at) { Time.utc(2026, 2, 15) }

      it "terminates it on that date and never bills it" do
        perform_enqueued_jobs(only: BillingOperations::ProcessJob) { expect(result).to be_success }
        travel_to(Time.utc(2026, 4, 1, 1)) { run_contract_clocks }

        expect(contract.reload).to have_attributes(status: "terminated", terminated_at: ended_at)
        expect(contract_rate_card.reload.next_billing_at).to be_nil
        expect(contract_rate_card.billing_operations.pending).to be_empty
        expect(customer.invoices).to be_empty
      end
    end

    context "when it was due to start during the pause" do
      let(:status) { :pending }
      let(:started_at) { Time.utc(2026, 2, 1) }

      it "bills it from the reactivation, on its planned billing day" do
        expect(result).to be_success
        run_contract_clocks
        expect(contract.reload).to be_active
        expect(customer.invoices).to be_empty

        travel_to(Time.utc(2026, 4, 1, 1)) { run_contract_clocks }
        # 31.00 for the 31 days of March, from March 10 to 31: 22 days.
        expect(customer.invoices.sole.fees.sole.amount_cents).to eq(2200)
      end
    end
  end

  context "when a record fails" do
    let(:contract) { create(:contract, organization:, customer:, status: :pending, started_at: Time.utc(2026, 2, 1)) }
    let(:subscription) do
      create(:subscription, organization:, customer:, started_at: Time.utc(2025, 12, 1), ending_at: Time.utc(2026, 2, 15))
    end

    before do
      contract
      subscription
      allow(Subscriptions::TerminateService).to receive(:call).and_raise(ActiveRecord::StaleObjectError)
    end

    it "settles the others, raises and keeps the clocks waiting" do
      expect { result }.to raise_error(ActiveRecord::StaleObjectError)
      expect(contract.reload.started_at).to eq(billing_pause.ended_at)
      expect(organization.billing_on_hold?).to be(true)
    end
  end

  context "when the organization is deactivated again" do
    include_context "with self-serve enabled"

    let(:organization) { create(:organization, :deactivated) }

    it "waits for the next reactivation" do
      expect(result).to be_success
      expect(billing_pause.reload.caught_up_at).to be_nil
    end
  end

  context "without a billing pause" do
    let(:billing_pause) { nil }

    it "fails with not found" do
      expect(result.error).to be_a(BaseService::NotFoundFailure)
    end
  end
end
