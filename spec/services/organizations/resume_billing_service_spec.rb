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
    expect(billing_pause.reload.settled_at).to eq(Time.current)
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

    context "when its downgrade was due during the pause" do
      let(:ending_at) { nil }
      let(:downgrade) do
        create(:subscription, :pending, :calendar, organization:, customer:, plan: create(:plan, organization:, amount_cents: 310, interval: "monthly"),
          previous_subscription: subscription, external_id: subscription.external_id, subscription_at: Time.utc(2025, 12, 1),
          created_at: Time.utc(2026, 1, 10), ending_at: Time.utc(2026, 2, 20))
      end

      before { downgrade }

      it "switches the plans first, then ends the new subscription" do
        expect { result }.not_to have_enqueued_job(BillSubscriptionJob)
        expect(subscription.reload).to have_attributes(status: "terminated", terminated_at: Time.utc(2026, 2, 1))
        expect(downgrade.reload).to have_attributes(status: "terminated", terminated_at: Time.utc(2026, 2, 20))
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

    context "when its start arrived just before the pause" do
      let(:status) { :pending }
      let(:started_at) { Time.utc(2026, 1, 14, 23, 58) }

      it "bills nothing for the pause" do
        expect(result).to be_success
        2.times { run_contract_clocks }
        expect(contract.reload).to be_active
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

  context "when a record keeps failing past a billing date" do
    let(:billing_pause) do
      create(:organization_billing_pause, organization:, started_at: Time.utc(2026, 1, 15), ended_at: Time.utc(2026, 3, 31, 14))
    end
    let(:dates) { {started_at: Time.utc(2025, 12, 1), subscription_at: Time.utc(2025, 12, 1), created_at: Time.utc(2025, 12, 1)} }
    let(:renewing) { create(:subscription, :calendar, organization:, customer:, **dates) }
    let(:ended) { create(:subscription, :calendar, organization:, customer:, ending_at: Time.utc(2026, 2, 15), **dates) }
    let(:incomplete) do
      create(:subscription, :incomplete, organization:, customer:, previous_subscription: ended, external_id: ended.external_id)
    end

    before do
      renewing
      incomplete
    end

    it "still bills that date once the pause is settled" do
      travel_to(Time.utc(2026, 4, 1, 0, 10)) do
        expect(described_class.call(billing_pause:)).to be_failure
        expect(billing_pause.reload.settled_at).to be_nil
        Subscriptions::OrganizationBillingService.call!(organization:)
      end
      expect(BillSubscriptionJob).not_to have_been_enqueued

      travel_to(Time.utc(2026, 4, 2, 0, 10)) do
        incomplete.update!(status: :canceled)
        described_class.call!(billing_pause: billing_pause.reload)
        expect(organization.reload.billing_on_hold?).to be(false)
        Subscriptions::OrganizationBillingService.call!(organization: organization.reload)
      end

      expect(BillSubscriptionJob).to have_been_enqueued
        .with([renewing], anything, invoicing_reason: :subscription_periodic).once
    end

    it "ends a subscription whose end date passed in between, with its final invoice" do
      renewing.update!(ending_at: Time.utc(2026, 4, 1, 9))

      travel_to(Time.utc(2026, 4, 2, 0, 10)) do
        incomplete.update!(status: :canceled)
        described_class.call!(billing_pause:)
      end

      expect(renewing.reload).to have_attributes(status: "terminated", terminated_at: Time.utc(2026, 4, 1, 9))
      expect(BillSubscriptionJob).to have_been_enqueued.with([renewing], anything, invoicing_reason: :subscription_terminating).once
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

  context "with two pauses not settled" do
    let(:later_pause) do
      create(:organization_billing_pause, organization:, started_at: Time.utc(2026, 4, 10), ended_at: Time.utc(2026, 5, 20, 14))
    end
    let(:renewing) do
      create(:subscription, :calendar, organization:, customer:, started_at: Time.utc(2025, 12, 1),
        subscription_at: Time.utc(2025, 12, 1), created_at: Time.utc(2025, 12, 1))
    end
    let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 1, 1)) }
    let(:contract_rate_card) do
      create(:contract_rate_card, organization:, contract:, units: 1, next_billing_at: Time.utc(2026, 2, 1),
        rate_card: create(:rate_card, organization:, product: create(:product, :fixed, organization:), billing_timing: "arrears", currency: "USD"),
        effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1))
    end

    before do
      renewing
      create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card, effective_from: Time.utc(2026, 1, 1), rate_properties: {"amount" => "31"})
      billing_pause
      later_pause
      travel_to(Time.utc(2026, 5, 20, 14, 1))
    end

    it "settles both together and still bills the dates between them" do
      expect(result).to be_success
      expect(organization.billing_pauses.unsettled).to be_empty

      expect(BillSubscriptionJob).to have_been_enqueued
        .with([renewing], Time.utc(2026, 4, 1, 12).to_i, invoicing_reason: :subscription_periodic).once
      expect(contract_rate_card.billing_operations.pending.sole.billing_at).to eq(Time.utc(2026, 4, 1))
    end

    it "does nothing for the second job" do
      result
      expect { described_class.call!(billing_pause: later_pause.reload) }.not_to have_enqueued_job(BillSubscriptionJob)
    end
  end

  context "when the organization is deactivated again" do
    include_context "with self-serve enabled"

    let(:organization) { create(:organization, :deactivated) }

    it "waits for the next reactivation" do
      expect(result).to be_success
      expect(billing_pause.reload.settled_at).to be_nil
    end
  end

  context "without a billing pause" do
    let(:billing_pause) { nil }

    it "fails with not found" do
      expect(result.error).to be_a(BaseService::NotFoundFailure)
    end
  end
end
