# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::Readjustments::Guard do
  describe ".period_check" do
    subject(:check) { described_class.period_check(subscription:, charges_from_datetime:) }

    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:) }
    let(:plan) { create(:plan, organization:) }
    let(:subscription) { create(:subscription, organization:, customer:, plan:, started_at: Time.zone.parse("2026-11-01")) }
    let(:charge) { create(:standard_charge, organization:, plan:, properties: {amount: "1"}) }
    let(:charges_from_datetime) { Time.zone.parse("2026-12-01") }
    let(:ingested) { Time.zone.parse("2026-12-14 10:01:00") }
    let(:cut_time) { Time.zone.parse("2026-12-14 10:00:05") }

    def progressive_invoice(trigger: nil, status: :finalized, created_at: Time.current)
      invoice = create(:invoice, status, customer:, organization:, invoice_type: :progressive_billing, progressive_billing_trigger: trigger, created_at:)
      create(:invoice_subscription, invoice:, subscription:, organization:, charges_from_datetime:, charges_to_datetime: Time.zone.parse("2026-12-31 23:59:59.999999"))
      invoice
    end

    def fee_of(invoice, code: "wallet_a", units: 5, cut: cut_time)
      create(:charge_fee, invoice:, subscription:, charge:, units:, organization:, grouped_by: {"target_wallet_code" => code}, properties: {"charges_to_datetime" => cut.iso8601(3), "timestamp" => ingested.iso8601(3)})
    end

    it "has neither a skip nor a cut for a period no progressive invoice billed" do
      expect(check).to have_attributes(skip: nil, cut: nil)
    end

    it "skips a period a usage threshold invoice billed, naming the invoice" do
      invoice = progressive_invoice

      expect(check).to have_attributes(skip: {reason: :progressive_invoice_in_period, invoice_id: invoice.id}, cut: nil)
    end

    it "does not count a draft progressive invoice" do
      progressive_invoice(trigger: :wallet_expiration, status: :draft)

      expect(check).to have_attributes(skip: nil, cut: nil)
    end

    it "gives the cut of the latest wallet expiration invoice, per charge, filter and code" do
      progressive_invoice(trigger: :wallet_expiration, created_at: 2.hours.ago).tap { fee_of(it, units: 3) }
      latest = progressive_invoice(trigger: :wallet_expiration, created_at: 1.hour.ago).tap { fee_of(it, units: 5) }

      expect(check.skip).to be_nil
      expect(check.cut).to eq(
        described_class::Cut.new(
          invoice_id: latest.id,
          groups: [described_class::CutGroup.new(charge_id: charge.id, charge_filter_id: nil, code: "wallet_a", time_cut: cut_time, ingestion_cut: ingested, units: 5)]
        )
      )
    end

    it "skips, as not provable, an expiration invoice whose fees carry no cut" do
      invoice = progressive_invoice(trigger: :wallet_expiration)
      create(:charge_fee, invoice:, subscription:, charge:, organization:, grouped_by: {"target_wallet_code" => "wallet_a"}, properties: {})

      expect(check.skip).to eq({reason: :billed_set_not_provable, invoice_id: invoice.id})
    end
  end
end
