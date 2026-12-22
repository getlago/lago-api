# frozen_string_literal: true

require "rails_helper"

describe "One-off invoice connections with multi_connection enabled" do
  include_context "with multi connection customer"

  let(:add_on) { create(:add_on, organization:, code: "setup", amount_cents: 3_000) }

  def create_invoice(connections: nil, invoice_customer: customer, omit_connections: false, **kwargs)
    payload = {
      external_customer_id: invoice_customer.external_id,
      currency: "EUR",
      fees: [{add_on_code: add_on.code, units: 2, unit_amount_cents: 1_500}]
    }
    payload[:connections] = connections unless omit_connections

    json = api_call(**kwargs) { post_with_token(organization, "/api/v1/invoices", {invoice: payload}) }
    json[:invoice] && Invoice.find(json[:invoice][:lago_id])
  end

  it "snapshots the customer defaults when no connections are sent" do
    invoice = create_invoice(omit_connections: true)

    expect(invoice).to be_finalized
    expect(invoice.fees_amount_cents).to eq(3_000) # 2 units * 1_500
    expect(snapshot(invoice)).to eq("payment" => stripe, "accounting" => netsuite, "crm" => salesforce)
  end

  it "treats empty connections as no request" do
    invoice = create_invoice(connections: {})

    expect(snapshot(invoice)).to eq("payment" => stripe, "accounting" => netsuite, "crm" => salesforce)
  end

  it "resolves each category on its own: pinned, inherited, skipped or omitted" do
    invoice = create_invoice(connections: {payment: {code: "gocardless_eu"}, accounting: {behavior: "inherit"}, crm: {behavior: "skip"}})

    expect(snapshot(invoice)).to eq("payment" => gocardless, "accounting" => netsuite)
    expect(invoice.invoice_connections).to contain_exactly(
      have_attributes(category: "payment", payment_provider_customer_id: gocardless.id, integration_customer_id: nil),
      have_attributes(category: "accounting", payment_provider_customer_id: nil, integration_customer_id: netsuite.id)
    )
  end

  it "pins non-default connections" do
    invoice = create_invoice(connections: {payment: {code: "gocardless_eu"}, accounting: {code: "xero_eu"}})

    expect(snapshot(invoice)).to eq("payment" => gocardless, "accounting" => xero, "crm" => salesforce)
  end

  it "issues an invoice without connections when every category is skipped" do
    invoice = create_invoice(connections: %w[payment tax accounting crm].index_with { {behavior: "skip"} })

    expect(invoice).to be_finalized
    expect(invoice.invoice_connections).to be_empty
  end

  it "gives each invoice its own snapshot" do
    gocardless_invoice = create_invoice(connections: {payment: {code: "gocardless_eu"}})
    default_invoice = create_invoice(omit_connections: true)
    no_crm_invoice = create_invoice(connections: {crm: {behavior: "skip"}})

    expect(snapshot(gocardless_invoice)).to eq("payment" => gocardless, "accounting" => netsuite, "crm" => salesforce)
    expect(snapshot(default_invoice)).to eq("payment" => stripe, "accounting" => netsuite, "crm" => salesforce)
    expect(snapshot(no_crm_invoice)).to eq("payment" => stripe, "accounting" => netsuite)
  end

  it "snapshots nothing for a customer without connections, and refuses codes it does not have" do
    bare_customer = create(:customer, organization:, external_id: "cust_bare")

    expect(create_invoice(invoice_customer: bare_customer, omit_connections: true).invoice_connections).to be_empty
    expect(create_invoice(invoice_customer: bare_customer, connections: {payment: {behavior: "skip"}}).invoice_connections).to be_empty

    expect { create_invoice(invoice_customer: bare_customer, connections: {payment: {code: "stripe_us"}}, raise_on_error: false) }
      .not_to change(Invoice, :count)
    expect(response).to have_http_status(:unprocessable_content)
    expect(json[:error_details][:connections]).to eq(["connection_not_found"])
  end

  it "refuses invalid connections without creating anything" do
    other_customer = create(:customer, organization:)
    create(:stripe_customer, customer: other_customer, code: "other_stripe")

    [
      [{payment: {code: "unknown"}}, "connection_not_found"],
      # A connection of another customer of the organization.
      [{payment: {code: "other_stripe"}}, "connection_not_found"],
      # An accounting code sent for the payment category.
      [{payment: {code: "xero_eu"}}, "connection_not_found"],
      [{payment: {behavior: "nonsense"}}, "invalid_connection_behavior"],
      # "specific" is implied by a code and is never sent.
      [{payment: {behavior: "specific"}}, "invalid_connection_behavior"],
      [{payment: {code: "gocardless_eu", behavior: "skip"}}, "invalid_connection_choice"]
    ].each do |connections, error_code|
      expect { create_invoice(connections:, raise_on_error: false) }
        .to not_change(Invoice, :count)
        .and not_change(Fee, :count)
        .and not_change(InvoiceConnection, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(json[:error_details][:connections]).to eq([error_code])
    end
  end

  it "keeps the snapshot when connections change after the invoice is issued" do
    invoice = create_invoice(connections: {payment: {code: "gocardless_eu"}, accounting: {code: "xero_eu"}})

    stripe.update!(is_default: false)
    gocardless.update!(is_default: true)
    salesforce.update!(is_default: false)

    expect(snapshot(invoice.reload)).to eq("payment" => gocardless, "accounting" => xero, "crm" => salesforce)

    # A deleted integration connection leaves the row, without its connection.
    xero.destroy!
    expect(invoice.reload.accounting_connection).to have_attributes(integration_customer_id: nil)
    expect(invoice.invoice_connections.count).to eq(3)

    # The next invoice follows the new defaults.
    expect(snapshot(create_invoice(omit_connections: true))).to eq("payment" => gocardless, "accounting" => netsuite)
  end

  it "stores no override for a one-off invoice, only its snapshot" do
    invoice = create_invoice(connections: {payment: {code: "gocardless_eu"}})

    expect(BillingObjectConnection.count).to eq(0)
    expect(invoice.payment_connection.connection).to eq(gocardless)
  end

  describe "through GraphQL" do
    include_context "with connections GraphQL mutations"

    def one_off_input(connections: nil, voided_invoice_id: nil)
      {
        customerId: customer.id,
        currency: "EUR",
        fees: [{addOnId: add_on.id, units: 1, unitAmountCents: 3_000, fromDatetime: Time.current.iso8601, toDatetime: Time.current.iso8601}],
        connections:,
        voidedInvoiceId: voided_invoice_id
      }.compact
    end

    it "snapshots the requested connections and refuses unknown ones" do
      invoice_id = create_invoice_mutation(one_off_input(connections: {payment: {code: "gocardless_eu"}, crm: {behavior: "skip"}}))["data"]["createInvoice"]["id"]
      expect(snapshot(Invoice.find(invoice_id))).to eq("payment" => gocardless, "accounting" => netsuite)

      result = create_invoice_mutation(one_off_input(connections: {payment: {code: "unknown"}}))
      expect(result["errors"].sole["extensions"]["details"]).to eq("connections" => ["connection_not_found"])
      expect(Invoice.count).to eq(1)
    end

    it "keeps the voided invoice's connections when regenerating it, unless others are sent" do
      invoice_id = create_invoice_mutation(one_off_input(connections: {payment: {code: "gocardless_eu"}, accounting: {code: "xero_eu"}}))["data"]["createInvoice"]["id"]
      invoice = Invoice.find(invoice_id)
      expect(snapshot(invoice)).to eq("payment" => gocardless, "accounting" => xero, "crm" => salesforce)

      void_invoice(invoice)
      expect(invoice).to be_voided

      # The customer defaults moving does not matter: the regenerated invoice keeps the voided one's connections.
      stripe.update!(is_default: false)
      gocardless.update!(is_default: true)
      salesforce.update!(is_default: false)

      regenerated_id = create_invoice_mutation(one_off_input(voided_invoice_id: invoice.id))["data"]["createInvoice"]["id"]
      expect(snapshot(Invoice.find(regenerated_id))).to eq("payment" => gocardless, "accounting" => xero, "crm" => salesforce)

      # Connections sent with the regeneration replace the voided invoice's.
      stripe_invoice_id = create_invoice_mutation(one_off_input(voided_invoice_id: invoice.id, connections: {payment: {code: "stripe_us"}}))["data"]["createInvoice"]["id"]
      expect(snapshot(Invoice.find(stripe_invoice_id))).to eq("payment" => stripe, "accounting" => netsuite)
    end
  end
end
