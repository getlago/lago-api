# frozen_string_literal: true

require "rails_helper"

# 9032 cents is 90.32 EUR, which has no exact Float representation: 9032 / 100.0 gives 90.31999999999999.
# Each example goes through the API and checks the precise unit amount the fees endpoint returns.
describe "Fee precise unit amount", :premium, transaction: false do
  include GraphQLHelper

  let(:organization) { create(:organization, webhook_url: nil, email_settings: []) }
  let(:customer) { create(:customer, organization:, currency: "EUR") }
  let(:membership) { create(:membership, organization:) }

  def fetch_fee(fee)
    get_with_token(organization, "/api/v1/fees/#{fee.id}")
    json[:fee]
  end

  def graphql(query, variables)
    result = execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: "invoices:update",
      query:,
      variables:
    )
    expect(result["errors"]).to be_nil
    result["data"]
  end

  describe "subscription fees on a draft invoice" do
    let(:customer) { create(:customer, organization:, currency: "EUR", invoice_grace_period: 3) }
    let(:plan) { create(:plan, organization:, interval: "monthly", amount_cents: 9032, amount_currency: "EUR") }
    let(:invoice) { customer.invoices.sole }
    let(:fee) { invoice.fees.subscription.sole }

    let(:create_mutation) do
      <<~GQL
        mutation($input: CreateAdjustedFeeInput!) {
          createAdjustedFee(input: $input) { id }
        }
      GQL
    end

    let(:preview_mutation) do
      <<~GQL
        mutation($input: PreviewAdjustedFeeInput!) {
          previewAdjustedFee(input: $input) { units amountCents preciseUnitAmount }
        }
      GQL
    end

    before do
      travel_to(DateTime.new(2026, 1, 1, 10)) do
        create_subscription(
          {
            external_customer_id: customer.external_id,
            external_id: customer.external_id,
            plan_code: plan.code,
            billing_time: "calendar"
          }
        )
      end

      travel_to(DateTime.new(2026, 2, 1, 10)) { perform_billing }
    end

    it "bills the full period with the exact precise unit amount" do
      expect(invoice).to be_draft
      expect(fetch_fee(fee)).to include(amount_cents: 9032, precise_unit_amount: "90.32") # 9032 cents / 100
    end

    it "keeps the exact unit amount when the units are adjusted" do
      travel_to(DateTime.new(2026, 2, 2, 10)) do
        graphql(create_mutation, {input: {invoiceId: invoice.id, feeId: fee.id, units: 3}})
        perform_all_enqueued_jobs
      end

      new_fee = invoice.reload.fees.subscription.sole
      expect(fetch_fee(new_fee)).to include(
        units: "3.0",
        amount_cents: 27_096, # 3 units * 9032 cents
        precise_unit_amount: "90.32" # 9032 cents / 100, was truncated to 90 before
      )
    end

    it "keeps the exact unit amount the user enters" do
      travel_to(DateTime.new(2026, 2, 2, 10)) do
        graphql(create_mutation, {input: {invoiceId: invoice.id, feeId: fee.id, units: 3, unitPreciseAmount: "0.07"}})
        perform_all_enqueued_jobs
      end

      new_fee = invoice.reload.fees.subscription.sole
      expect(new_fee.adjusted_fee.unit_precise_amount_cents).to eq(BigDecimal("7")) # 0.07 * 100, was 7.000000000000001
      expect(fetch_fee(new_fee)).to include(
        amount_cents: 21, # 3 units * 7 cents
        precise_unit_amount: "0.07"
      )
    end

    it "previews adjusted units with the exact unit amount" do
      data = graphql(preview_mutation, {input: {invoiceId: invoice.id, feeId: fee.id, units: 3}})

      expect(data["previewAdjustedFee"]).to include(
        "units" => 3.0,
        "amountCents" => "27096", # 3 units * 9032 cents
        "preciseUnitAmount" => 90.32
      )
    end

    it "previews an adjusted unit amount exactly" do
      data = graphql(preview_mutation, {input: {invoiceId: invoice.id, feeId: fee.id, units: 3, unitPreciseAmount: "4.02"}})

      expect(data["previewAdjustedFee"]).to include(
        "amountCents" => "1206", # 3 units * 402 cents
        "preciseUnitAmount" => 4.02 # 4.02 * 100 as a Float is 401.99999999999994
      )
    end

    it "keeps the invoice working when the unit amount is not a number" do
      travel_to(DateTime.new(2026, 2, 2, 10)) do
        graphql(create_mutation, {input: {invoiceId: invoice.id, feeId: fee.id, units: 3, unitPreciseAmount: "NaN"}})
        perform_all_enqueued_jobs
      end

      new_fee = invoice.reload.fees.subscription.sole
      expect(fetch_fee(new_fee)).to include(amount_cents: 0, precise_unit_amount: "0.0")
    end
  end

  describe "subscription fees regenerated from a voided invoice" do
    let(:plan) { create(:plan, organization:, interval: "monthly", amount_cents: 9032, amount_currency: "EUR", pay_in_advance: true) }
    let(:mutation) do
      <<~GQL
        mutation($input: RegenerateInvoiceInput!) {
          regenerateFromVoided(input: $input) { id }
        }
      GQL
    end

    it "regenerates adjusted units with the exact unit amount" do
      travel_to(DateTime.new(2026, 1, 1, 10)) do
        create_subscription(
          {
            external_customer_id: customer.external_id,
            external_id: customer.external_id,
            plan_code: plan.code,
            billing_time: "calendar"
          }
        )
      end

      invoice = customer.invoices.sole
      fee = invoice.fees.subscription.sole
      expect(fetch_fee(fee)).to include(amount_cents: 9032, precise_unit_amount: "90.32")

      void_invoice(invoice)
      expect(invoice).to be_voided

      data = graphql(mutation, {input: {voidedInvoiceId: invoice.id, fees: [{id: fee.id, subscriptionId: fee.subscription_id, units: 3}]}})
      perform_all_enqueued_jobs

      regenerated_fee = Invoice.find(data.dig("regenerateFromVoided", "id")).fees.subscription.sole
      expect(fetch_fee(regenerated_fee)).to include(
        amount_cents: 27_096, # 3 units * 9032 cents
        precise_unit_amount: "90.32"
      )
    end
  end

  describe "one-off fees" do
    let(:add_on) { create(:add_on, organization:, amount_cents: 9032) }

    it "stores the exact precise unit amount" do
      create_one_off_invoice(customer, [add_on])

      fee = customer.invoices.sole.fees.add_on.sole
      expect(fetch_fee(fee)).to include(amount_cents: 9032, precise_unit_amount: "90.32")
    end

    it "divides by the subunit of a three-decimal currency" do
      create_one_off_invoice(customer, [add_on], currency: "KWD")

      fee = customer.invoices.sole.fees.add_on.sole
      expect(fetch_fee(fee)).to include(amount_currency: "KWD", precise_unit_amount: "9.032") # 9032 / 1000
    end
  end

  describe "paid credit fees" do
    it "stores the exact precise unit amount" do
      create_wallet({
        external_customer_id: customer.external_id,
        rate_amount: "90.32",
        currency: "EUR",
        paid_credits: "1",
        invoice_requires_successful_payment: false
      })

      fee = customer.invoices.sole.fees.credit.sole
      expect(fetch_fee(fee)).to include(amount_cents: 9032, precise_unit_amount: "90.32") # 1 credit * 90.32
    end
  end

  describe "minimum commitment fees" do
    let(:plan) { create(:plan, organization:, interval: "monthly", amount_cents: 0, amount_currency: "EUR") }

    before { create(:commitment, :minimum_commitment, plan:, amount_cents: 9032) }

    it "stores the exact precise unit amount of the shortfall" do
      travel_to(DateTime.new(2026, 1, 1, 10)) do
        create_subscription(
          {
            external_customer_id: customer.external_id,
            external_id: customer.external_id,
            plan_code: plan.code,
            billing_time: "calendar"
          }
        )
      end

      travel_to(DateTime.new(2026, 2, 1, 10)) { perform_billing }

      fee = customer.invoices.sole.fees.commitment.sole
      expect(fetch_fee(fee)).to include(amount_cents: 9032, precise_unit_amount: "90.32") # 9032 commitment - 0 billed
    end
  end
end
