# frozen_string_literal: true

require "rails_helper"

RSpec.describe Organizations::SkippedBillingPeriodsService do
  subject(:result) { described_class.call(organization:) }

  let(:organization) { create(:organization) }
  let(:timezone) { "UTC" }
  let(:customer) { create(:customer, organization:, name: "Acme", timezone:) }
  let(:started_at) { Time.utc(2026, 1, 20, 9) }
  let(:ended_at) { Time.utc(2026, 3, 10, 14) }
  let(:billable_metric) { create(:billable_metric, organization:) }

  before { create(:organization_billing_pause, :settled, organization:, started_at:, ended_at:) }

  def create_event(timestamp, external_id:, code: billable_metric.code)
    create(:event, organization_id: organization.id, external_subscription_id: external_id, code:, timestamp:)
  end

  def dates
    result.periods.map { [it.billing_date, it.period_started_at.to_date, it.period_ended_at.to_date] }
  end

  context "without an organization" do
    let(:other) { described_class.call(organization: nil) }

    it "returns a not found failure" do
      expect(other).to be_failure
      expect(other.error.error_code).to eq("organization_not_found")
    end
  end

  context "with a subscription" do
    let(:interval) { "monthly" }
    let(:plan) { create(:plan, organization:, interval:) }
    let(:billing_time) { :calendar }
    let(:subscription_started_at) { Time.utc(2025, 11, 5) }
    let(:subscription_attributes) { {} }
    let(:subscription) do
      create(:subscription, organization:, customer:, plan:, billing_time:, started_at: subscription_started_at,
        subscription_at: subscription_started_at, created_at: subscription_started_at, **subscription_attributes)
    end

    before do
      create(:standard_charge, plan:, billable_metric:)
      subscription
    end

    it "lists each skipped period with its usage" do
      create_event(Time.utc(2025, 12, 31), external_id: subscription.external_id)
      create_event(Time.utc(2026, 1, 5), external_id: subscription.external_id)
      create_event(Time.utc(2026, 1, 19), external_id: subscription.external_id)
      create_event(Time.utc(2026, 1, 25), external_id: subscription.external_id)
      create_event(Time.utc(2026, 1, 6), external_id: "other")
      create_event(Time.utc(2026, 2, 3), external_id: subscription.external_id)
      create_event(Time.utc(2026, 3, 2), external_id: subscription.external_id)

      expect(result).to be_success
      expect(result.periods.map(&:to_h)).to match([
        {
          deactivated_at: started_at, reactivated_at: ended_at,
          external_customer_id: customer.external_id, customer_name: "Acme",
          type: "subscription", external_id: subscription.external_id, items: plan.code,
          billing_date: Date.new(2026, 2, 1), period_started_at: Time.utc(2026, 1, 1),
          period_ended_at: match_datetime(Time.utc(2026, 1, 31).end_of_day),
          events_count: 3, events_before_deactivation_count: 2, progressive_billing_invoices: []
        },
        hash_including(
          billing_date: Date.new(2026, 3, 1), period_started_at: Time.utc(2026, 2, 1),
          events_count: 1, events_before_deactivation_count: 0
        )
      ])
    end

    context "with a charge billed in advance" do
      let(:advance_metric) { create(:billable_metric, organization:) }

      before { create(:standard_charge, :pay_in_advance, plan:, billable_metric: advance_metric) }

      it "leaves out its events, which are already billed" do
        create_event(Time.utc(2026, 1, 5), external_id: subscription.external_id, code: advance_metric.code)

        expect(result.periods.map(&:events_count)).to eq([0, 0])
      end
    end

    context "with a progressive billing invoice in the period" do
      before do
        invoice = create(:invoice, organization:, customer:, number: "ACM-1", status: :finalized)
        create(:invoice_subscription, subscription:, invoice:, invoicing_reason: :progressive_billing, timestamp: Time.utc(2026, 1, 12))
      end

      it "gives its number" do
        expect(result.periods.map(&:progressive_billing_invoices)).to eq([["ACM-1"], []])
      end
    end

    context "when the organization was deactivated during a billing day" do
      let(:started_at) { Time.utc(2026, 2, 1, 9) }

      it "lists the period that was not billed before" do
        expect(dates.first).to eq([Date.new(2026, 2, 1), Date.new(2026, 1, 1), Date.new(2026, 1, 31)])
      end

      it "leaves out the period when it was billed before" do
        create(:invoice_subscription, subscription:, recurring: true, invoicing_reason: :subscription_periodic, timestamp: Time.utc(2026, 2, 1, 1))

        expect(dates).to eq([[Date.new(2026, 3, 1), Date.new(2026, 2, 1), Date.new(2026, 2, 28)]])
      end
    end

    context "when the organization was reactivated on a billing day" do
      let(:ended_at) { Time.utc(2026, 3, 1, 14) }

      it "lists the period of that day" do
        expect(dates.map(&:first)).to eq([Date.new(2026, 2, 1), Date.new(2026, 3, 1)])
      end
    end

    context "with a customer in another timezone" do
      let(:timezone) { "America/New_York" }
      let(:ended_at) { Time.utc(2026, 3, 1, 3) }

      it "reads the billing dates in it" do
        expect(result.periods.sole).to have_attributes(
          billing_date: Date.new(2026, 2, 1),
          period_started_at: Time.utc(2026, 1, 1, 5),
          period_ended_at: match_datetime(Time.utc(2026, 2, 1, 5) - 1.second)
        )
      end
    end

    context "with an anniversary subscription" do
      let(:billing_time) { :anniversary }

      it "follows its anniversary" do
        expect(dates).to eq([
          [Date.new(2026, 2, 5), Date.new(2026, 1, 5), Date.new(2026, 2, 4)],
          [Date.new(2026, 3, 5), Date.new(2026, 2, 5), Date.new(2026, 3, 4)]
        ])
      end
    end

    context "with a yearly plan" do
      let(:interval) { "yearly" }

      it "lists nothing when its billing date is outside the pause" do
        expect(result.periods).to be_empty
      end

      context "when its charges are billed monthly" do
        let(:plan) { create(:plan, organization:, interval:, bill_charges_monthly: true) }

        it "lists the monthly periods" do
          expect(dates.map(&:first)).to eq([Date.new(2026, 2, 1), Date.new(2026, 3, 1)])
        end
      end
    end

    context "with a yearly plan that bills only its fixed charges monthly" do
      let(:plan) { create(:plan, organization:, interval: "yearly", bill_fixed_charges_monthly: true) }
      let(:started_at) { Time.utc(2025, 12, 20) }

      before { create(:fixed_charge, organization:, plan:) }

      it "counts the usage only in the period that bills it" do
        create_event(Time.utc(2025, 12, 5), external_id: subscription.external_id)
        create_event(Time.utc(2026, 1, 5), external_id: subscription.external_id)

        expect(result.periods.map { [it.billing_date, it.period_started_at, it.events_count] }).to eq([
          [Date.new(2026, 1, 1), subscription_started_at, 1],
          [Date.new(2026, 2, 1), Time.utc(2026, 1, 1), 0],
          [Date.new(2026, 3, 1), Time.utc(2026, 2, 1), 0]
        ])
      end
    end

    context "when the subscription ended during the pause" do
      let(:subscription_attributes) { {status: :terminated, terminated_at: Time.utc(2026, 2, 10)} }

      it "lists the period up to its end" do
        expect(result.periods.map { [it.billing_date, it.period_ended_at] }).to match([
          [Date.new(2026, 2, 1), match_datetime(Time.utc(2026, 1, 31).end_of_day)],
          [Date.new(2026, 2, 10), Time.utc(2026, 2, 10)]
        ])
      end

      it "leaves out the last period when it has a final invoice" do
        create(:invoice_subscription, subscription:, invoicing_reason: :subscription_terminating, timestamp: Time.utc(2026, 2, 10))

        expect(dates.map(&:first)).to eq([Date.new(2026, 2, 1)])
      end
    end

    context "when the subscription ended before the pause" do
      let(:subscription_attributes) { {status: :terminated, terminated_at: Time.utc(2026, 1, 10)} }

      it "lists nothing" do
        expect(result.periods).to be_empty
      end
    end

    context "when the subscription started at the reactivation" do
      let(:subscription_started_at) { ended_at }

      it "lists nothing" do
        expect(result.periods).to be_empty
      end
    end

    context "when the subscription was created after the reactivation with a start in the past" do
      let(:subscription_attributes) { {created_at: ended_at + 1.day} }

      it "lists nothing" do
        expect(result.periods).to be_empty
      end
    end

    context "with a second pause" do
      before do
        create(:organization_billing_pause, :settled, organization:, started_at: Time.utc(2026, 5, 20), ended_at: Time.utc(2026, 6, 2))
      end

      it "lists the periods of both" do
        expect(dates.map(&:first)).to eq([Date.new(2026, 2, 1), Date.new(2026, 3, 1), Date.new(2026, 6, 1)])
      end
    end

    context "when the pause is not settled" do
      before { organization.billing_pauses.update_all(settled_at: nil) } # rubocop:disable Rails/SkipsModelValidations

      it "lists nothing" do
        expect(result.periods).to be_empty
      end
    end

    context "with the subscription of another organization" do
      subject(:result) { described_class.call(organization: create(:organization_billing_pause, :settled, started_at:, ended_at:).organization) }

      it "lists nothing" do
        expect(result.periods).to be_empty
      end
    end
  end

  context "with a contract" do
    let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2025, 12, 1)) }
    let(:usage) { create(:product, organization:, billable_metric:, code: "usage") }
    let(:seats) { create(:product, :fixed, organization:, code: "seats") }
    let(:usage_card) { create_card(usage) }
    let(:seats_card) { create_card(seats) }

    def create_card(product)
      create(:contract_rate_card, organization:, contract:, rate_card: create(:rate_card, organization:, product:, billing_timing: "arrears"))
    end

    def create_operation(card, action_type, month, **attributes)
      create(:billing_operation, organization:, contract_rate_card: card, action_type:, reason: :periodic_continuation,
        billing_at: month + 1.month, target_cycle_started_at: month, processed_at: ended_at + 5.minutes, **attributes)
    end

    before do
      create_operation(usage_card, "close_metered_arrears", Time.utc(2026, 1, 1))
      create_operation(seats_card, "close_fixed_arrears", Time.utc(2026, 1, 1))
      create_operation(seats_card, "close_fixed_arrears", Time.utc(2026, 2, 1))
    end

    it "groups the products of a period and counts the usage" do
      create_event(Time.utc(2026, 1, 5), external_id: contract.external_id)
      create_event(Time.utc(2026, 1, 25), external_id: contract.external_id)
      create_event(Time.utc(2026, 2, 1), external_id: contract.external_id)

      expect(result.periods).to match([
        have_attributes(
          type: "contract", external_id: contract.external_id, external_customer_id: customer.external_id,
          items: "usage seats", billing_date: Date.new(2026, 2, 1), period_started_at: Time.utc(2026, 1, 1),
          period_ended_at: Time.utc(2026, 2, 1), events_count: 2, events_before_deactivation_count: 1
        ),
        have_attributes(items: "seats", billing_date: Date.new(2026, 3, 1), events_count: 0)
      ])
    end

    it "leaves out what is billed, pending, outside the pause or only groups paid fees" do
      BillingOperation.where(contract_rate_card: seats_card).delete_all
      month = Time.utc(2026, 2, 1)
      create_operation(seats_card, "close_fixed_arrears", month, invoice: create(:invoice, organization:, customer:))
      create_operation(seats_card, "close_fixed_arrears", month, processed_at: nil)
      create_operation(seats_card, "close_fixed_arrears", Time.utc(2026, 3, 1))
      create_operation(seats_card, "close_fixed_arrears", Time.utc(2025, 12, 1))
      create_operation(seats_card, "regroup_paid_fees", month)

      expect(result.periods.map(&:items)).to eq(["usage"])
    end
  end

  context "with the ClickHouse events store", clickhouse: true, transaction: false do
    let(:organization) { create(:organization, clickhouse_events_store: true) }
    let(:day) { Time.utc(2026, 1, 5) }

    it "counts the events of a subscription once each" do
      plan = create(:plan, organization:, interval: "monthly")
      create(:standard_charge, plan:, billable_metric:)
      subscription = create(:subscription, organization:, customer:, plan:, started_at: Time.utc(2025, 11, 5),
        subscription_at: Time.utc(2025, 11, 5), created_at: Time.utc(2025, 11, 5))
      attributes = {organization_id: organization.id, external_subscription_id: subscription.external_id, code: billable_metric.code}
      create_list(:clickhouse_events_raw, 2, **attributes, transaction_id: "same", timestamp: day)
      create(:clickhouse_events_raw, **attributes, transaction_id: "during", timestamp: Time.utc(2026, 1, 25))

      expect(result.periods.first).to have_attributes(events_count: 2, events_before_deactivation_count: 1)
    end

    it "counts the events of a contract once each" do
      contract = create(:contract, organization:, customer:, started_at: Time.utc(2025, 12, 1))
      rate_card = create(:rate_card, organization:, product: create(:product, organization:, billable_metric:), billing_timing: "arrears")
      create(:billing_operation, organization:, contract_rate_card: create(:contract_rate_card, organization:, contract:, rate_card:),
        action_type: "close_metered_arrears", reason: :periodic_continuation, billing_at: Time.utc(2026, 2, 1),
        target_cycle_started_at: Time.utc(2026, 1, 1), processed_at: ended_at + 5.minutes)
      attributes = {organization_id: organization.id, external_contract_id: contract.external_id, code: billable_metric.code}
      create_list(:clickhouse_product_events_enriched, 2, **attributes, transaction_id: "same", timestamp: day)
      create(:clickhouse_product_events_enriched, **attributes, transaction_id: "during", timestamp: Time.utc(2026, 1, 25))

      expect(result.periods.sole).to have_attributes(events_count: 2, events_before_deactivation_count: 1)
    end
  end
end
