# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::Readjustments::Guard do
  describe ".progressive_check" do
    subject(:check) { described_class.progressive_check(subscription:, charges_from_datetime:) }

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

    it "gives the cut of the wallet expiration invoice cut last, per charge, filter and code" do
      progressive_invoice(trigger: :wallet_expiration, created_at: 2.hours.ago).tap { fee_of(it, units: 3, cut: cut_time - 3.seconds) }
      latest = progressive_invoice(trigger: :wallet_expiration, created_at: 1.hour.ago).tap { fee_of(it, units: 5) }

      expect(check.skip).to be_nil
      expect(check.cut).to eq(
        described_class::Cut.new(
          invoice_id: latest.id,
          groups: [described_class::CutGroup.new(charge_id: charge.id, charge_filter_id: nil, code: "wallet_a", time_cut: cut_time, ingestion_cut: ingested, units: 5)]
        )
      )
    end

    it "takes the invoice cut last, though another one was created after it" do
      latest = progressive_invoice(trigger: :wallet_expiration, created_at: 2.hours.ago).tap { fee_of(it, units: 5) }
      progressive_invoice(trigger: :wallet_expiration, created_at: 1.hour.ago).tap { fee_of(it, units: 3, cut: cut_time - 3.seconds) }

      expect(check.cut.invoice_id).to eq(latest.id)
    end

    it "skips, as not provable, a period where one of the expiration invoices carries no cut, as the one cut last is not known" do
      progressive_invoice(trigger: :wallet_expiration, created_at: 2.hours.ago).tap { fee_of(it, units: 5) }
      broken = progressive_invoice(trigger: :wallet_expiration, created_at: 1.hour.ago)
      create(:charge_fee, invoice: broken, subscription:, charge:, organization:, grouped_by: {"target_wallet_code" => "wallet_a"}, properties: {})

      expect(check).to have_attributes(skip: {reason: :billed_set_not_provable, invoice_id: broken.id}, cut: nil)
    end

    it "skips, as not provable, an expiration invoice whose fees carry no cut" do
      invoice = progressive_invoice(trigger: :wallet_expiration)
      create(:charge_fee, invoice:, subscription:, charge:, organization:, grouped_by: {"target_wallet_code" => "wallet_a"}, properties: {})

      expect(check.skip).to eq({reason: :billed_set_not_provable, invoice_id: invoice.id})
    end
  end

  describe ".period_check" do
    subject(:check) { described_class.period_check(subscription:, period_start:) }

    around { |example| travel_to(Time.zone.parse("2026-12-14 12:00:00")) { example.run } }

    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:) }
    let(:plan) { create(:plan, organization:) }
    let(:subscription) { create(:subscription, organization:, customer:, plan:, started_at: Time.zone.parse("2026-11-01")) }
    let(:open_dates) { Subscriptions::DatesService.new_instance(subscription, Time.current, current_usage: true) }
    let(:period_start) { open_dates.charges_from_datetime.iso8601 }

    it "gives the bounds of the open period, with no draft invoice and no skip" do
      expect(check).to have_attributes(bounds: [open_dates.charges_from_datetime, open_dates.charges_to_datetime], draft_invoice_id: nil, skip: nil, cut: nil)
    end

    it "skips an open period while the customer has an active coupon" do
      create(:applied_coupon, customer:, coupon: create(:coupon, organization:), organization:)

      expect(check).to have_attributes(bounds: nil, skip: {reason: :active_coupon_in_open_period})
    end

    it "skips a coupon applied between a plan and the write, which is what a writer asks it again for" do
      expect(check.skip).to be_nil

      create(:applied_coupon, customer:, coupon: create(:coupon, organization:), organization:)

      expect(described_class.period_check(subscription:, period_start:).skip).to eq({reason: :active_coupon_in_open_period})
    end

    it "gives a progressive invoice's skip, with the bounds the plan walks" do
      invoice = create(:invoice, :finalized, customer:, organization:, invoice_type: :progressive_billing)
      create(:invoice_subscription, invoice:, subscription:, organization:, charges_from_datetime: open_dates.charges_from_datetime, charges_to_datetime: open_dates.charges_to_datetime)

      expect(check).to have_attributes(bounds: [open_dates.charges_from_datetime, open_dates.charges_to_datetime], skip: {reason: :progressive_invoice_in_period, invoice_id: invoice.id})
    end

    context "when the period is a draft invoice's" do
      let(:period_start) { "2026-10-01T00:00:00Z" }
      let(:draft) { create(:invoice, :draft, customer:, organization:, coupons_amount_cents: coupons) }
      let(:coupons) { 0 }

      before do
        create(:invoice_subscription, invoice: draft, subscription:, organization:, charges_from_datetime: Time.zone.parse("2026-10-01"), charges_to_datetime: Time.zone.parse("2026-10-31 23:59:59"))
      end

      it "gives its bounds and its invoice id" do
        expect(check).to have_attributes(bounds: [Time.zone.parse("2026-10-01"), Time.zone.parse("2026-10-31 23:59:59")], draft_invoice_id: draft.id, skip: nil)
      end

      context "with coupons" do
        let(:coupons) { 100 }

        it "skips it, naming the invoice" do
          expect(check).to have_attributes(bounds: nil, skip: {reason: :draft_with_coupons, invoice_id: draft.id})
        end
      end
    end

    context "when the period is neither the open one nor a draft's" do
      let(:period_start) { "2026-10-01T00:00:00Z" }

      it "skips it" do
        expect(check).to have_attributes(bounds: nil, skip: {reason: :period_not_open})
      end
    end
  end

  describe ".billed?" do
    let(:time_cut) { Time.zone.parse("2026-12-14 10:00:05") }
    let(:ingestion_cut) { Time.zone.parse("2026-12-14 10:01:00") }
    let(:cut) do
      described_class::Cut.new(
        invoice_id: "inv",
        groups: [
          described_class::CutGroup.new(charge_id: "ch", charge_filter_id: nil, code: "wallet_a", time_cut:, ingestion_cut:, units: 5),
          described_class::CutGroup.new(charge_id: "ch", charge_filter_id: "cf", code: "wallet_b", time_cut: time_cut + 1.second, ingestion_cut: ingestion_cut + 1.second, units: 2)
        ]
      )
    end
    let(:event) { {charge_id: "ch", charge_filter_id: nil, original_code: "wallet_a", timestamp: time_cut - 1.second, enriched_at: ingestion_cut - 1.second} }

    def move
      Struct.new(*event.keys).new(*event.values)
    end

    it "is true for an event dated and enriched before the cuts" do
      expect(described_class.billed?(move, cut)).to be(true)
    end

    it "is true at exactly the time cut and the ingestion cut" do
      event.merge!(timestamp: time_cut, enriched_at: ingestion_cut)

      expect(described_class.billed?(move, cut)).to be(true)
    end

    it "is false for a late event: dated before the time cut, enriched after the ingestion cut" do
      event[:enriched_at] = ingestion_cut + 0.001.seconds

      expect(described_class.billed?(move, cut)).to be(false)
    end

    it "is false for an event dated after the time cut, whenever it was enriched" do
      event[:timestamp] = time_cut + 0.001.seconds

      expect(described_class.billed?(move, cut)).to be(false)
    end

    it "takes the cuts of the group of the event's charge filter and code" do
      event.merge!(charge_filter_id: "cf", original_code: "wallet_b", timestamp: time_cut + 1.second, enriched_at: ingestion_cut + 1.second)

      expect(described_class.billed?(move, cut)).to be(true)
      event[:original_code] = "wallet_a"
      expect(described_class.billed?(move, cut)).to be(false)
    end

    it "is false for another charge" do
      event[:charge_id] = "other"

      expect(described_class.billed?(move, cut)).to be(false)
    end

    it "is false when no invoice billed the period" do
      expect(described_class.billed?(move, nil)).to be(false)
    end
  end
end
