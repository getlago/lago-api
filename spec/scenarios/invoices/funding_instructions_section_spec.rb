# frozen_string_literal: true

require "rails_helper"

describe "Funding instructions invoice section", :scenarios, type: :request do
  let(:organization) { create(:organization, webhook_url: nil) }
  let(:stripe_provider) { create(:stripe_provider, organization:) }
  let(:add_on) { create(:add_on, organization:, amount_cents: 10_000) }
  let(:manual_section) { create(:invoice_custom_section, organization:) }
  let(:external_id) { "customer-funding-instructions" }
  let(:funding_instructions) do
    ::Stripe::StripeObject.construct_from(
      bank_transfer: {
        type: "eu_bank_transfer",
        country: "FR",
        financial_addresses: [
          {
            type: "iban",
            iban: {
              account_holder_name: "Stripe Technology Europe Limited",
              bic: "SXPYDEHH",
              country: "DE",
              iban: "DE00000000000000000000"
            }
          }
        ]
      }
    )
  end

  before do
    allow(::Stripe::Customer).to receive(:update).and_return(BaseService::Result.new)
    allow(::Stripe::Customer).to receive(:create_funding_instructions).and_return(funding_instructions)

    stub_request(:get, %r{/v1/customers/[^/]+$}).and_return(
      status: 200, body: get_stripe_fixtures("customer_retrieve_response.json")
    )
    stub_request(:get, %r{/v1/customers/[^/]+/payment_methods}).and_return(
      status: 200, body: get_stripe_fixtures("customer_list_payment_methods_empty_response.json")
    )
    stub_request(:post, "https://api.stripe.com/v1/payment_intents").and_return(
      {status: 200, body: {id: "pi_first", object: "payment_intent", status: "processing"}.to_json},
      {status: 200, body: {id: "pi_second", object: "payment_intent", status: "processing"}.to_json}
    )
  end

  def upsert_stripe_customer(provider_payment_methods, **params)
    create_or_update_customer({
      external_id:,
      name: "Funding customer",
      country: "FR",
      currency: "EUR",
      billing_configuration: {
        payment_provider: "stripe",
        payment_provider_code: stripe_provider.code,
        provider_customer_id: "cus_funding",
        provider_payment_methods:
      },
      **params
    })
  end

  it "stops printing the bank transfer section once customer_balance is removed" do
    # Stripe is only updated, and the bank transfer details fetched, for a customer that already exists
    upsert_stripe_customer(%w[card], invoice_custom_section_codes: [manual_section.code])
    upsert_stripe_customer(%w[customer_balance])
    customer = organization.customers.find_by!(external_id:)
    funding_code = "funding_instructions_#{customer.id}"
    funding_section = organization.invoice_custom_sections.find_by!(code: funding_code)

    travel_to(Time.zone.parse("2026-11-03T10:00:00")) do
      create_one_off_invoice(customer, [add_on])
    end
    first_invoice = customer.invoices.sole
    expect(first_invoice.applied_invoice_custom_sections.map(&:code)).to match_array([manual_section.code, funding_code])

    upsert_stripe_customer(%w[sepa_debit card])

    travel_to(Time.zone.parse("2026-11-10T10:00:00")) do
      create_one_off_invoice(customer, [add_on])
    end
    second_invoice = customer.invoices.where.not(id: first_invoice.id).sole
    expect(second_invoice.applied_invoice_custom_sections.map(&:code)).to eq([manual_section.code])
    expect(first_invoice.reload.applied_invoice_custom_sections.map(&:code)).to match_array([manual_section.code, funding_code])

    upsert_stripe_customer(%w[customer_balance])

    expect(customer.reload.system_generated_invoice_custom_sections).to eq([funding_section])
    expect(customer.manual_selected_invoice_custom_sections).to eq([manual_section])
    expect(InvoiceCustomSection.where(code: funding_code).count).to eq(1)
  end

  it "reattaches the section when customer_balance is added back without provider_customer_id" do
    upsert_stripe_customer(%w[card])
    upsert_stripe_customer(%w[customer_balance])
    customer = organization.customers.find_by!(external_id:)
    funding_section = organization.invoice_custom_sections.find_by!(code: "funding_instructions_#{customer.id}")
    expect(customer.system_generated_invoice_custom_sections).to eq([funding_section])

    upsert_stripe_customer(%w[card])
    expect(customer.reload.system_generated_invoice_custom_sections).to be_empty

    # v1 updates Stripe, and syncs, whenever the provider customer has an id: v2 does it only when the request has one
    organization.update!(feature_flags: organization.feature_flags | ["product_catalog"])
    api_call do
      put_with_token(
        organization,
        "/api/v2/customers/#{external_id}",
        {customer: {payment_provider: "stripe", payment_provider_code: stripe_provider.code, provider_payment_methods: %w[customer_balance]}}
      )
    end
    perform_all_enqueued_jobs

    expect(customer.reload.system_generated_invoice_custom_sections).to eq([funding_section])
  end
end
