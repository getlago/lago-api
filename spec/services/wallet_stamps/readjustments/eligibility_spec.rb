# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::Readjustments::Eligibility, cache: :memory do
  subject(:result) { described_class.call!(customer:, overflow:, subscriptions:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:plan) { create(:plan, organization:) }
  let(:subscription) { create(:subscription, organization:, customer:, plan:, started_at: Time.zone.parse("2026-11-01")) }
  let(:subscriptions) { [subscription] }
  let(:metric) { create(:sum_billable_metric, organization:) }
  let(:other_metric) { create(:sum_billable_metric, organization:) }
  let(:period) { Subscriptions::DatesService.new_instance(subscription, Time.current, current_usage: true).charges_from_datetime.iso8601 }
  let(:overflow) { {[subscription.id, period, metric.id, "wallet_a"] => 500} }

  around { |example| travel_to(Time.zone.parse("2026-12-14 12:00:00")) { example.run } }

  before do
    create(:standard_charge, organization:, plan:, billable_metric: metric, properties: {amount: "1"})
    create(:standard_charge, organization:, plan:, billable_metric: other_metric, properties: {amount: "1"})
    subscription
    allow(Rails.logger).to receive(:info)
  end

  def queries_of_the_call
    overflow
    subscriptions

    queries_during { result }
  end

  def queries_during
    queries = []
    callback = ->(*, payload) { queries << payload[:sql] unless payload[:name] == "SCHEMA" || payload[:cached] }

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    queries
  end

  it "is plannable for a period the plan can walk" do
    expect(result.plannable).to be(true)
    expect(result.skips).to eq([])
  end

  context "with several active subscriptions" do
    let(:subscriptions) { [subscription, create(:subscription, organization:, customer:, plan:)] }

    it "refuses before any query, with one line naming the subscriptions" do
      queries = queries_of_the_call

      expect(queries).to eq([])
      expect(result.plannable).to be(false)
      expect(Rails.logger).to have_received(:info).with(a_string_including("skipped reason=several_subscriptions", "subscription_ids=#{subscriptions.map(&:id).join(",")}")).once
    end
  end

  context "with two metrics overflowing in one period" do
    let(:key) { [subscription.id, period, metric.id, "wallet_a"] }
    let(:other_key) { [subscription.id, period, other_metric.id, "wallet_a"] }
    let(:overflow) { {key => 500, other_key => 500} }

    def period_queries(overflow)
      queries_during { described_class.call!(customer:, overflow:, subscriptions:) }.grep(/FROM "invoice_subscriptions"/)
    end

    it "looks the period up once for both: as many invoice subscription queries as for one" do
      overflow
      subscriptions

      expect(period_queries({key => 500, other_key => 500}).size).to eq(period_queries({key => 500}).size)
      expect(result.plannable).to be(true)
    end
  end

  context "with two metrics overflowing in a period that has a finalized progressive invoice" do
    let(:key) { [subscription.id, period, metric.id, "wallet_a"] }
    let(:other_key) { [subscription.id, period, other_metric.id, "wallet_a"] }
    let(:overflow) { {key => 500, other_key => 500} }
    let(:invoice) { create(:invoice, :finalized, customer:, organization:, invoice_type: :progressive_billing) }

    before do
      Invoices::CreateInvoiceSubscriptionService.call!(invoice:, subscriptions: [subscription], timestamp: Time.current.to_i, invoicing_reason: :progressive_billing)
    end

    it "skips each metric with its own charge, though the period outcome is cached for both" do
      charges = subscription.plan.charges.index_by(&:billable_metric_id)

      expect(result.plannable).to be(false)
      expect(result.skips.map { [it[:billable_metric_id], it[:charge_id], it[:reason], it[:invoice_id]] }).to match_array(
        [
          [metric.id, charges[metric.id].id, :progressive_invoice_in_period, invoice.id],
          [other_metric.id, charges[other_metric.id].id, :progressive_invoice_in_period, invoice.id]
        ]
      )
    end
  end

  context "with a metric that overflows under two codes and cannot be planned" do
    let(:metric) { create(:max_billable_metric, organization:, field_name: "tokens") }
    let(:overflow) { {[subscription.id, period, metric.id, "wallet_a"] => 500, [subscription.id, period, metric.id, "wallet_b"] => 500} }

    it "logs its skip once" do
      expect(result.plannable).to be(false)
      expect(Rails.logger).to have_received(:info).with(a_string_including("skipped reason=metric_not_supported", "billable_metric_id=#{metric.id}")).once
    end
  end

  context "with a metric of another organization, or one that is gone" do
    let(:overflow) { {[subscription.id, period, SecureRandom.uuid, "wallet_a"] => 500} }

    it "skips it and says so" do
      expect(result.plannable).to be(false)
      expect(Rails.logger).to have_received(:info).with(a_string_including("skipped reason=billable_metric_not_found", "subscription_id=#{subscription.id}")).once
    end
  end

  context "with a subscription the customer does not have" do
    let(:overflow) { {[SecureRandom.uuid, period, metric.id, "wallet_a"] => 500} }

    it "skips it and says so" do
      expect(result.plannable).to be(false)
      expect(Rails.logger).to have_received(:info).with(a_string_including("skipped reason=subscription_not_found")).once
    end
  end

  context "with the subscription of a draft that is no longer active" do
    let(:old_subscription) { create(:subscription, :terminated, organization:, customer:, plan:, started_at: Time.zone.parse("2026-09-01"), terminated_at: Time.zone.parse("2026-11-01")) }
    let(:overflow) { {[old_subscription.id, "2026-10-01T00:00:00Z", metric.id, "wallet_a"] => 500} }

    before do
      create(:invoice_subscription, invoice: create(:invoice, :draft, customer:, organization:), subscription: old_subscription, organization:, charges_from_datetime: Time.zone.parse("2026-10-01"), charges_to_datetime: Time.zone.parse("2026-10-31 23:59:59"))
    end

    it "is plannable, looked up on the customer rather than among the active ones" do
      expect(result.plannable).to be(true)
    end
  end

  context "with an expiration invoice of the period whose fee names a charge filter the charge no longer has" do
    let(:invoice) { create(:invoice, :finalized, customer:, organization:, invoice_type: :progressive_billing, progressive_billing_trigger: :wallet_expiration) }
    let(:charge) { subscription.plan.charges.find_by!(billable_metric: metric) }
    let(:lost_filter) { create(:charge_filter, charge:, properties: {amount: "2"}) }

    before do
      Invoices::CreateInvoiceSubscriptionService.call!(invoice:, subscriptions: [subscription], timestamp: Time.current.to_i, invoicing_reason: :progressive_billing)
      create(
        :charge_fee, invoice:, subscription:, charge:, charge_filter: lost_filter, organization:, units: 5,
        grouped_by: {"target_wallet_code" => "wallet_a"},
        properties: {"charges_to_datetime" => "2026-12-14T10:00:05.000Z", "timestamp" => "2026-12-14T10:01:00.000Z"}
      )
      lost_filter.discard!
    end

    it "is not plannable, as the plan would skip it: the billed set cannot be told" do
      expect(result.plannable).to be(false)
      expect(result.skips).to include(hash_including(reason: :billed_set_not_provable, invoice_id: invoice.id, charge_id: charge.id))
    end
  end

  context "with an expiration invoice of the period that a run found not to add up" do
    let(:invoice) { create(:invoice, :finalized, customer:, organization:, invoice_type: :progressive_billing, progressive_billing_trigger: :wallet_expiration) }
    let(:charge) { subscription.plan.charges.find_by!(billable_metric: metric) }
    let(:key) { [subscription.id, period, metric.id] }

    before do
      Invoices::CreateInvoiceSubscriptionService.call!(invoice:, subscriptions: [subscription], timestamp: Time.current.to_i, invoicing_reason: :progressive_billing)
      create(
        :charge_fee, invoice:, subscription:, charge:, organization:, units: 5,
        grouped_by: {"target_wallet_code" => "wallet_a"},
        properties: {"charges_to_datetime" => "2026-12-14T10:00:05.000Z", "timestamp" => "2026-12-14T10:01:00.000Z"}
      )
    end

    it "is plannable while no run found it so" do
      expect(result.plannable).to be(true)
    end

    context "with the mismatch of that invoice remembered" do
      before { WalletStamps::Readjustments::Marker.write_unproven(customer, {key => invoice.id}) }

      it "is not plannable, asking no ClickHouse and logging the skip with the invoice" do
        expect(result.plannable).to be(false)
        expect(result.skips).to include(hash_including(reason: :billed_units_mismatch, invoice_id: invoice.id, charge_id: charge.id, billable_metric_id: metric.id))
      end
    end

    context "with the mismatch of another invoice remembered" do
      before { WalletStamps::Readjustments::Marker.write_unproven(customer, {key => SecureRandom.uuid}) }

      it "is plannable: a different invoice has to be proved again" do
        expect(result.plannable).to be(true)
      end
    end
  end
end
