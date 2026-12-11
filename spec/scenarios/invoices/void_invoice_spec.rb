# frozen_string_literal: true

require "rails_helper"

describe "Void Invoice Scenarios", :premium do
  include GraphQLHelper

  let(:organization) { create(:organization, webhook_url: nil) }
  let(:tax) { create(:tax, :applied_to_billing_entity, organization:, rate: 20) }
  let(:customer) { create(:customer, organization:) }
  let(:plan) { create(:plan, organization:, amount_cents: 1000, pay_in_advance: true) }

  before do
    tax
    stub_pdf_generation
  end

  context "when voiding a basic invoice" do
    it "marks the invoice as voided" do
      travel_to(DateTime.new(2023, 1, 1)) do
        create_subscription(
          {
            external_customer_id: customer.external_id,
            external_id: "sub_#{customer.external_id}",
            plan_code: plan.code
          }
        )
      end

      subscription = customer.subscriptions.first
      invoice = subscription.invoices.first
      expect(invoice).to be_present
      expect(invoice).to be_finalized

      void_invoice(invoice, {generate_credit_note: true, credit_amount: 1200, refund_amount: 0})

      invoice.reload
      expect(invoice).to be_voided
      expect(invoice.voided_at).to be_present
      expect(invoice.credit_notes.count).to eq(1)

      credit_note = invoice.credit_notes.first
      expect(credit_note).to be_present
      expect(credit_note.credit_status).to eq("available")
      expect(credit_note.credit_amount_cents).to eq(1200)
      expect(credit_note.refund_amount_cents).to eq(0)
      expect(credit_note.total_amount_cents).to eq(1200)
      expect(credit_note.status).to eq("finalized")
    end
  end

  context "when voiding a fully paid invoice" do
    it "voids the invoice and creates a credit note with refund" do
      # Create a subscription
      travel_to(DateTime.new(2023, 1, 1)) do
        create_subscription(
          {
            external_customer_id: customer.external_id,
            external_id: "sub_paid_#{customer.external_id}",
            plan_code: plan.code
          }
        )
      end

      subscription = customer.subscriptions.first
      invoice = subscription.invoices.first
      expect(invoice).to be_present
      expect(invoice).to be_finalized

      Payments::ManualCreateService.call(
        organization:,
        params: {invoice_id: invoice.id, amount_cents: invoice.total_amount_cents, reference: "payment_ref_1"}
      )

      void_invoice(invoice, {generate_credit_note: true, credit_amount: 0, refund_amount: invoice.total_amount_cents})

      invoice.reload
      expect(invoice.payment_status).to eq("succeeded")
      expect(invoice).to be_voided
      expect(invoice.voided_at).to be_present
      expect(invoice.credit_notes.count).to eq(1)

      credit_note = invoice.credit_notes.first
      expect(credit_note).to be_present
      expect(credit_note.credit_amount_cents).to eq(0)
      expect(credit_note.refund_amount_cents).to eq(invoice.total_amount_cents)
      expect(credit_note.total_amount_cents).to eq(invoice.total_amount_cents)
      expect(credit_note.status).to eq("finalized")
    end
  end

  context "when voiding an invoice with partial credit and refund" do
    it "creates a partial credit note and a voided credit note for the remaining amount" do
      # Create a subscription
      travel_to(DateTime.new(2023, 1, 1)) do
        create_subscription(
          {
            external_customer_id: customer.external_id,
            external_id: "sub_partial_#{customer.external_id}",
            plan_code: plan.code
          }
        )
      end

      subscription = customer.subscriptions.first
      invoice = subscription.invoices.first
      expect(invoice).to be_present
      expect(invoice).to be_finalized

      Payments::ManualCreateService.call(
        organization:,
        params: {invoice_id: invoice.id, amount_cents: 300, reference: "payment_ref_partial"}
      )

      invoice.reload
      expect(invoice.payment_status).to eq("pending")

      total_amount = invoice.total_amount_cents
      partial_amount = total_amount / 2
      credit_amount = partial_amount - 300
      refund_amount = 300

      void_invoice(invoice, {generate_credit_note: true, credit_amount: credit_amount, refund_amount: refund_amount})

      invoice.reload
      expect(invoice).to be_voided
      expect(invoice.voided_at).to be_present
      expect(invoice.credit_notes.count).to eq(2)

      first_credit_note = invoice.credit_notes.order(created_at: :asc).first
      expect(first_credit_note).to be_present
      expect(first_credit_note.credit_amount_cents).to eq(credit_amount)
      expect(first_credit_note.refund_amount_cents).to eq(refund_amount)
      expect(first_credit_note.total_amount_cents).to eq(partial_amount)
      expect(first_credit_note.status).to eq("finalized")
      expect(first_credit_note.credit_status).to eq("available")
      expect(first_credit_note).not_to be_voided

      second_credit_note = invoice.credit_notes.order(created_at: :asc).last
      expect(second_credit_note).to be_present
      expect(second_credit_note.total_amount_cents).to eq(total_amount - partial_amount)
      expect(second_credit_note.refund_amount_cents).to eq(0)
      expect(second_credit_note.status).to eq("finalized")
      expect(second_credit_note.credit_status).to eq("voided")
      expect(second_credit_note).to be_voided
    end
  end

  context "when regenerating a voided invoice twice" do
    let(:membership) { create(:membership, organization:) }
    let(:mutation) do
      <<~GQL
        mutation($input: RegenerateInvoiceInput!) {
          regenerateFromVoided(input: $input) { id }
        }
      GQL
    end

    def regenerate_through_mutation(voided_invoice, fees)
      execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: "invoices:update",
        query: mutation,
        variables: {input: {voidedInvoiceId: voided_invoice.id, fees:}}
      )
    end

    it "creates a single replacement and refuses the second regeneration" do
      travel_to(DateTime.new(2023, 1, 1)) do
        create_subscription(
          {
            external_customer_id: customer.external_id,
            external_id: "sub_regenerate_#{customer.external_id}",
            plan_code: plan.code
          }
        )
      end

      invoice = customer.subscriptions.sole.invoices.sole
      subscription_fee = invoice.fees.sole
      expect(subscription_fee.amount_cents).to eq(1000) # plan amount, paid in advance
      expect(invoice.total_amount_cents).to eq(1200) # 1000 + 20% billing entity tax (200)

      void_invoice(invoice)
      expect(invoice).to be_voided
      expect(invoice.credit_notes).to be_empty

      fees = [{id: subscription_fee.id, units: 1}]

      first_result = regenerate_through_mutation(invoice, fees)
      perform_all_enqueued_jobs
      expect(first_result["errors"]).to be_nil

      replacement = Invoice.find(first_result.dig("data", "regenerateFromVoided", "id"))
      expect(replacement).to have_attributes(
        voided_invoice_id: invoice.id,
        status: "finalized",
        fees_amount_cents: 1000, # 1 unit * 1000 cents
        total_amount_cents: 1200 # 1000 + 20% tax (200)
      )

      second_result = regenerate_through_mutation(invoice, fees)
      perform_all_enqueued_jobs

      expect(second_result["errors"].first["extensions"]).to include("status" => 403, "code" => "invoice_already_regenerated")
      expect(second_result.dig("data", "regenerateFromVoided")).to be_nil

      # The voided invoice and its single replacement, each 1000 + 200 tax
      expect(customer.invoices.pluck(:id, :total_amount_cents)).to match_array([[invoice.id, 1200], [replacement.id, 1200]])
      expect(Invoice.where(voided_invoice_id: invoice.id).pluck(:id)).to eq([replacement.id])
    end
  end
end
