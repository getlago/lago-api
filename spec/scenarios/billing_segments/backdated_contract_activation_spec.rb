# frozen_string_literal: true

require "rails_helper"

# A contract created with a start in the past owes every cycle that is already due at
# activation, the current advance cycle included. The schedule job that activation
# enqueues bills them right after the request, without waiting for the hourly clock.
describe "A backdated contract bills every due cycle on activation" do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let(:customer) { organization.customers.find_by!(external_id: "backdated-customer") }
  let(:contract) { organization.contracts.find_by!(external_id: "backdated-contract") }
  let(:card) { contract.applied_rate_cards.sole }
  let(:started_at) { Time.utc(2026, 11, 1) }
  let(:activated_at) { Time.utc(2026, 12, 7, 14, 43, 57) }
  let(:billing_anchor_date) { started_at.to_date }
  let(:billing_timing) { "advance" }
  let(:proration) { true }
  # The catalog is set up on this day, from which its rate applies.
  let(:catalog_set_up_at) { Time.utc(2026, 10, 30) }
  let(:contract_status) { nil }

  around do |example|
    travel_to(catalog_set_up_at)
    example.run
  ensure
    travel_back
  end

  before do
    stub_pdf_generation
    create_or_update_customer({external_id: "backdated-customer", timezone: "UTC", currency: "USD"})

    api_call do
      post_with_token(organization, "/api/v2/products", {product: {
        name: "Monthly fixed", code: "monthly-product", product_type: "fixed"
      }})
    end
    api_call do
      post_with_token(organization, "/api/v2/rate_cards", {rate_card: {
        name: "Monthly advance", code: "monthly-card", product_code: "monthly-product", currency: "USD",
        billing_timing:, proration:,
        rates: [{
          code: "monthly-rate", effective_from: catalog_set_up_at.iso8601, rate_model: "standard",
          billing_interval_count: 1, billing_interval_unit: "month", rate_properties: {amount: "100"}
        }]
      }})
    end
    api_call do
      post_with_token(organization, "/api/v2/plans", {plan: {name: "Monthly plan", code: "monthly-plan", currency: "USD"}})
    end
    api_call do
      post_with_token(organization, "/api/v2/plans/monthly-plan/applied_rate_cards", {
        applied_rate_card: {rate_card_code: "monthly-card", units: 1,
                            rate_phases: [{code: "default", position: 1, billing_interval_cycle_count: nil}]}
      })
    end
    travel_to(activated_at) do
      api_call do
        post_with_token(organization, "/api/v2/contracts", {contract: {
          code: "backdated-contract", external_id: "backdated-contract", external_customer_id: "backdated-customer",
          plan_code: "monthly-plan", started_at: started_at.iso8601, billing_anchor_date: billing_anchor_date.iso8601,
          status: contract_status
        }.compact})
      end
    end
  end

  def fee_periods
    Fee.where(contract:).order(Arel.sql("properties->>'from_datetime'")).map do |fee|
      [fee.amount_cents, Time.zone.parse(fee.properties["from_datetime"]).to_date, Time.zone.parse(fee.properties["to_datetime"]).to_date]
    end
  end

  it "invoices the elapsed November cycle and the current December advance cycle" do
    invoices = Invoice.where(customer:).order(:created_at).to_a
    fees = invoices.flat_map(&:fees).sort_by { it.properties["from_datetime"] }

    expect(invoices.map(&:status)).to eq(%w[finalized finalized])
    expect(fees.map(&:amount_cents)).to eq([10_000, 10_000]) # 1 unit * $100 per month, full cycles.
    expect(fees.map { it.properties.slice("from_datetime", "to_datetime") }).to eq([
      {"from_datetime" => Time.utc(2026, 11, 1).iso8601(6),
       "to_datetime" => BillingSegment.inclusive_end(Time.utc(2026, 12, 1)).iso8601(6)},
      {"from_datetime" => Time.utc(2026, 12, 1).iso8601(6),
       "to_datetime" => BillingSegment.inclusive_end(Time.utc(2027, 1, 1)).iso8601(6)}
    ])
    expect(card.billing_operations.pending).to be_empty
    expect(card.reload.next_billing_at).to eq(Time.utc(2027, 1, 1))
  end

  context "when the hourly clock runs after the activation" do
    it "creates no further operation, fee or invoice for the billed cycles" do
      # The next *:17 tick after the activation, before the January cycle is due.
      travel_to(Time.utc(2026, 12, 7, 15, 17)) do
        expect do
          perform_enqueued_jobs do
            Clock::ScheduleBillingOperationsJob.perform_now
            Clock::ProcessBillingOperationsJob.perform_now
          end
        end.to not_change(BillingOperation, :count).from(2)
          .and not_change(Fee, :count).from(2)
          .and not_change(Invoice, :count).from(2)
      end
      expect(card.reload.next_billing_at).to eq(Time.utc(2027, 1, 1))
    end
  end

  context "when the contract started several cycles back" do
    let(:started_at) { Time.utc(2026, 9, 1) }
    let(:catalog_set_up_at) { Time.utc(2026, 8, 30) }

    it "invoices every elapsed cycle and the current advance cycle" do
      expect(Invoice.where(customer:).pluck(:status)).to eq(%w[finalized] * 4)
      expect(fee_periods).to eq([
        [10_000, Date.new(2026, 9, 1), Date.new(2026, 9, 30)],
        [10_000, Date.new(2026, 10, 1), Date.new(2026, 10, 31)],
        [10_000, Date.new(2026, 11, 1), Date.new(2026, 11, 30)],
        [10_000, Date.new(2026, 12, 1), Date.new(2026, 12, 31)]
      ])
      expect(card.reload.next_billing_at).to eq(Time.utc(2027, 1, 1))
    end

    context "when the card bills in arrears" do
      let(:billing_timing) { "arrears" }

      it "invoices the closed cycles only, the December one not being due yet" do
        expect(Invoice.where(customer:).pluck(:status)).to eq(%w[finalized] * 3)
        expect(fee_periods).to eq([
          [10_000, Date.new(2026, 9, 1), Date.new(2026, 9, 30)],
          [10_000, Date.new(2026, 10, 1), Date.new(2026, 10, 31)],
          [10_000, Date.new(2026, 11, 1), Date.new(2026, 11, 30)]
        ])
        expect(card.billing_operations.pending).to be_empty
        expect(card.reload.next_billing_at).to eq(Time.utc(2027, 1, 1))
      end
    end
  end

  context "when the contract is published from a draft" do
    let(:contract_status) { "draft" }

    before do
      travel_to(activated_at) do
        api_call { post_with_token(organization, "/api/v2/contracts/backdated-contract/publish") }
      end
    end

    it "invoices the same cycles as a contract created active" do
      expect(contract.reload).to be_active
      expect(Invoice.where(customer:).pluck(:status)).to eq(%w[finalized finalized])
      expect(fee_periods).to eq([
        [10_000, Date.new(2026, 11, 1), Date.new(2026, 11, 30)],
        [10_000, Date.new(2026, 12, 1), Date.new(2026, 12, 31)]
      ])
      expect(card.reload.next_billing_at).to eq(Time.utc(2027, 1, 1))
    end
  end

  context "when the contract starts within its first anchored cycle" do
    let(:started_at) { Time.utc(2026, 11, 15) }
    let(:billing_anchor_date) { Date.new(2026, 11, 1) }

    it "prorates the first cycle and bills the current one in full" do
      expect(fee_periods).to eq([
        [(10_000 * 16 / 30.0).round, Date.new(2026, 11, 15), Date.new(2026, 11, 30)], # Nov 15-30 is 16 of 30 days.
        [10_000, Date.new(2026, 12, 1), Date.new(2026, 12, 31)]
      ])
      expect(card.reload.next_billing_at).to eq(Time.utc(2027, 1, 1))
    end

    context "without proration" do
      let(:proration) { false }

      it "bills both cycles in full" do
        expect(fee_periods).to eq([
          [10_000, Date.new(2026, 11, 15), Date.new(2026, 11, 30)],
          [10_000, Date.new(2026, 12, 1), Date.new(2026, 12, 31)]
        ])
        expect(card.reload.next_billing_at).to eq(Time.utc(2027, 1, 1))
      end
    end
  end
end
