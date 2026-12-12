# frozen_string_literal: true

require "rails_helper"

# A card billed in advance runs out of schedule once its last cycle before the contract end is
# billed. Extending the end must give it new cycles to bill, without billing January again.
describe "An active contract whose end is extended", :premium do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let(:customer) { organization.customers.find_by!(external_id: "extended-customer") }
  let(:contract) { organization.contracts.find_by!(external_id: "extended-contract") }
  let(:started_at) { Time.zone.parse("2026-01-01 00:00:00") }
  let(:ended_at) { Time.zone.parse("2026-02-01 00:00:00") }
  let(:extended_ended_at) { Time.zone.parse("2026-03-01 00:00:00") }

  around do |example|
    travel_to(started_at - 1.day)
    example.run
  ensure
    travel_back
  end

  before do
    stub_pdf_generation
    create_or_update_customer({external_id: "extended-customer", timezone: "UTC", currency: "USD"})

    api_call do
      post_with_token(organization, "/api/v2/products", {product: {name: "Platform", code: "platform", product_type: "fixed"}})
    end
    api_call do
      post_with_token(organization, "/api/v2/rate_cards", {rate_card: {
        name: "Platform", code: "platform-advance", product_code: "platform", currency: "USD",
        billing_timing: "advance", proration: false,
        rates: [{
          code: "platform-rate", effective_from: started_at.iso8601, rate_model: "standard",
          billing_interval_unit: "month", rate_properties: {amount: "31"}
        }]
      }})
    end
    api_call do
      post_with_token(organization, "/api/v2/plans", {plan: {name: "Extended plan", code: "extended-plan", currency: "USD"}})
    end
    api_call do
      post_with_token(organization, "/api/v2/plans/extended-plan/applied_rate_cards", {
        applied_rate_card: {rate_card_code: "platform-advance", units: 1}
      })
    end

    travel_to(started_at + 5.minutes) do
      api_call do
        post_with_token(organization, "/api/v2/contracts", {contract: {
          external_id: "extended-contract", external_customer_id: "extended-customer", plan_code: "extended-plan",
          code: "default",
          started_at: started_at.iso8601, ended_at: ended_at.iso8601
        }})
      end
    end
  end

  def update_end(at:, to:)
    travel_to(at) do
      api_call do
        put_with_token(organization, "/api/v2/contracts/extended-contract", {contract: {ended_at: to&.iso8601}})
      end
    end
  end

  def run_clock(at:)
    travel_to(at) do
      clock_job do
        Clock::TerminateEndedContractsJob.perform_later
        Clock::ScheduleBillingOperationsJob.perform_later
        Clock::ProcessBillingOperationsJob.perform_later
      end
    end
  end

  def card
    contract.applied_rate_cards.sole
  end

  context "when the end is extended" do
    let(:extension_dates) { [Time.zone.parse("2026-01-15 10:00:00")] }

    before do
      extension_dates.each { |at| update_end(at:, to: extended_ended_at) }
      run_clock(at: ended_at + 5.minutes)
    end

    it "bills the extended month once, without billing January again" do
      expect(contract).to have_attributes(status: "active", ended_at: extended_ended_at)

      invoices = Invoice.where(customer:).order(:created_at)
      # $31 monthly rate, one unit, full cycle: January on activation, February on Feb 1
      expect(invoices.map(&:total_amount_cents)).to eq([3_100, 3_100])
      expect(Fee.where(invoice: invoices).count).to eq(2)

      operations = BillingOperation.where(customer:).order(:billing_at)
      expect(operations.pluck(:action_type, :coverage_started_at, :coverage_ended_at)).to eq([
        ["renew_fixed_advance", started_at, ended_at],
        ["renew_fixed_advance", ended_at, extended_ended_at]
      ])
      expect(operations.map(&:processed_at)).to all(be_present)
    end

    context "when the same extension is sent again" do
      let(:extension_dates) { [Time.zone.parse("2026-01-15 10:00:00"), Time.zone.parse("2026-01-20 10:00:00")] }

      it "bills February only once" do
        invoices = Invoice.where(customer:).order(:created_at)
        # $31 monthly rate, one unit, full cycle: January on activation, February on Feb 1
        expect(invoices.map(&:total_amount_cents)).to eq([3_100, 3_100])
        expect(Fee.where(invoice: invoices).count).to eq(2)
        expect(BillingOperation.where(customer:).order(:billing_at).pluck(:coverage_started_at, :coverage_ended_at)).to eq([
          [started_at, ended_at],
          [ended_at, extended_ended_at]
        ])
      end
    end
  end

  context "when the end is cleared" do
    before { update_end(at: Time.zone.parse("2026-01-15 10:00:00"), to: nil) }

    it "restarts the clock at the old end and keeps renewing every month" do
      expect(contract.ended_at).to be_nil
      expect(card.next_billing_at).to eq(ended_at)

      run_clock(at: ended_at + 5.minutes)
      run_clock(at: extended_ended_at + 5.minutes)

      invoices = Invoice.where(customer:).order(:created_at)
      # $31 monthly rate, one unit, full cycle, no proration: January, February and March
      expect(invoices.map(&:total_amount_cents)).to eq([3_100, 3_100, 3_100])
      expect(BillingOperation.where(customer:).order(:billing_at).pluck(:coverage_started_at, :coverage_ended_at)).to eq([
        [started_at, ended_at],
        [ended_at, extended_ended_at],
        [extended_ended_at, Time.zone.parse("2026-04-01 00:00:00")]
      ])
      expect(card.next_billing_at).to eq(Time.zone.parse("2026-04-01 00:00:00"))
    end
  end

  # Known gap, left as on main: the next obligation after a stub starts at the
  # following cycle, so a restart would skip Feb 15 - Mar 1. The card stays stopped.
  context "when the last cycle was billed partially" do
    let(:ended_at) { Time.zone.parse("2026-02-15 00:00:00") }
    let(:stub_started_at) { Time.zone.parse("2026-02-01 00:00:00") }

    before do
      run_clock(at: stub_started_at + 5.minutes)
      update_end(at: Time.zone.parse("2026-02-10 10:00:00"), to: Time.zone.parse("2026-04-01 00:00:00"))
    end

    it "leaves the clock stopped and bills nothing more" do
      expect(card.next_billing_at).to be_nil

      run_clock(at: Time.zone.parse("2026-03-01 00:05:00"))

      expect(BillingOperation.where(customer:).order(:billing_at).pluck(:coverage_started_at, :coverage_ended_at)).to eq([
        [started_at, stub_started_at],
        [stub_started_at, ended_at]
      ])
      expect(Invoice.where(customer:).count).to eq(2)
      expect(card.reload.next_billing_at).to be_nil
    end
  end
end
