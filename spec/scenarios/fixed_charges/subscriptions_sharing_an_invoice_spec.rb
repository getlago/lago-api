# frozen_string_literal: true

require "rails_helper"

describe "Fixed charges of two subscriptions to the same plan on one invoice" do
  let(:organization) { create(:organization, webhook_url: nil) }
  let(:customer) { create(:customer, organization:) }
  let(:plan) { create(:plan, organization:, amount_cents: 0, interval: "monthly", pay_in_advance: false) }

  before do
    create(:fixed_charge, plan:, units: 1, properties: {amount: "25"}, pay_in_advance:)

    travel_to(Time.zone.local(2024, 3, 1)) do
      %w[sub_1 sub_2].each do |external_id|
        create_subscription(
          {
            external_customer_id: customer.external_id,
            external_id:,
            plan_code: plan.code,
            billing_time: "calendar"
          }
        )
      end
    end
  end

  [false, true].each do |in_advance|
    context "when the fixed charge is paid in #{in_advance ? "advance" : "arrears"}" do
      let(:pay_in_advance) { in_advance }

      it "bills it once for each subscription" do
        travel_to(Time.zone.local(2024, 4, 1, 1)) do
          perform_billing
          perform_billing
        end

        invoice = customer.invoices.joins(:invoice_subscriptions)
          .where(invoice_subscriptions: {invoicing_reason: "subscription_periodic"}).distinct.sole

        expect(invoice.fees.fixed_charge.map { [it.subscription.external_id, it.amount_cents] })
          .to match_array([["sub_1", 2500], ["sub_2", 2500]])
        expect(invoice.total_amount_cents).to eq(5000)
        expect(invoice).to be_all_fixed_charges_have_fees
      end
    end
  end
end
