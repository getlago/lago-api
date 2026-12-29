# frozen_string_literal: true

require "rails_helper"

# August closed at midnight, and CS requests the deletion ten minutes later, before the hourly clock billed it. The
# request terminates the contract, so the clock must still bill August, as it does for a contract terminated by hand.
describe "A deletion requested after a contract cycle closed still bills that cycle", :premium do
  let(:organization) { create(:organization, name: "Closing Inc", feature_flags: ["product_catalog"], webhook_url: nil) }
  let(:customer) { organization.customers.find_by!(external_id: "closing-customer") }
  let(:contract) { organization.contracts.find_by!(external_id: "closing-contract") }
  let(:started_at) { Time.zone.parse("2026-08-01 00:00:00") }
  let(:requested_at) { Time.zone.parse("2026-09-01 00:10:00") }
  let(:cs_admin) { create(:user, email: "cs@getlago.com", cs_admin: true) }

  around do |example|
    travel_to(started_at - 1.day)
    example.run
  ensure
    travel_back
  end

  before do
    stub_pdf_generation
    create_or_update_customer({external_id: "closing-customer", currency: "USD"})

    api_call do
      post_with_token(organization, "/api/v2/products", {product: {name: "Platform", code: "platform", product_type: "fixed"}})
    end
    api_call do
      post_with_token(organization, "/api/v2/rate_cards", {rate_card: {
        name: "platform-arrears", code: "platform-arrears", product_code: "platform", currency: "USD",
        billing_timing: "arrears", proration: true,
        rates: [{
          code: "platform-arrears-rate", effective_from: started_at.iso8601, rate_model: "standard",
          billing_interval_unit: "month", rate_properties: {amount: "100"}
        }]
      }})
    end
    api_call do
      post_with_token(organization, "/api/v2/plans", {plan: {name: "Closing plan", code: "closing-plan", currency: "USD"}})
    end
    api_call do
      post_with_token(organization, "/api/v2/plans/closing-plan/applied_rate_cards", {
        applied_rate_card: {rate_card_code: "platform-arrears", units: 1}
      })
    end

    travel_to(started_at + 5.minutes) do
      api_call do
        post_with_token(organization, "/api/v2/contracts", {contract: {
          external_id: "closing-contract", code: "default", external_customer_id: "closing-customer",
          plan_code: "closing-plan", started_at: started_at.iso8601
        }})
      end
    end

    travel_to(requested_at) do
      clock_job do
        Admin::RequestOrganizationDeletionService.call!(
          actor: cs_admin, organization:, organization_name: "Closing Inc", reason: "The customer asked for its deletion"
        )
      end
    end

    travel_to(requested_at + 1.hour) do
      clock_job { Clock::ScheduleBillingOperationsJob.perform_later }
    end
  end

  it "terminates the contract and bills August, then the served day of September, on the next clock run" do
    expect(contract).to have_attributes(status: "terminated", terminated_at: requested_at)

    invoices = Invoice.where(customer:).sort_by { it.fees.sole.properties["from_datetime"] }
    expect(invoices.map { [it.status, it.fees.sole.properties["from_datetime"].to_date, it.total_amount_cents] }).to eq([
      ["finalized", Date.new(2026, 8, 1), 10_000],
      ["finalized", Date.new(2026, 9, 1), (10_000 * 1.fdiv(30)).round] # the termination day, 1 of September's 30 days
    ])
  end
end
