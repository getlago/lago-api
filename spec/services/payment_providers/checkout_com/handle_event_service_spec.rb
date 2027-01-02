# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::CheckoutCom::HandleEventService do
  subject(:handle_event_service) { described_class.new(organization:, event_json:) }

  let_it_be(:organization) { create(:organization) }

  let(:event_json) do
    {
      id: "evt_123",
      type: event_type,
      data: {
        id: "pay_123",
        amount: 105_000,
        currency: "CLP",
        source: {id: "src_123", type: "card", last4: "4242", scheme: "Visa", expiry_month: 12, expiry_year: 2030},
        customer: {id: "cus_123"},
        metadata: {lago_payable_id: "invoice_id", lago_payable_type: "Invoice"}
      }
    }.to_json
  end
  let(:event_type) { "payment_captured" }

  describe "#call" do
    it "dispatches a captured payment to the invoice payment service with converted amount" do
      allow(Invoices::Payments::CheckoutComService).to receive(:call!).and_return(true)

      result = handle_event_service.call

      expect(result).to be_success
      expect(Invoices::Payments::CheckoutComService).to have_received(:call!).with(
        :update_payment_status,
        organization_id: organization.id,
        status: "Captured",
        amount_cents: 1050,
        checkout_com_payment: an_object_having_attributes(
          id: "pay_123",
          status: "Captured",
          source_id: "src_123",
          provider_customer_id: "cus_123"
        )
      )
    end

    context "with a payment request payable" do
      let(:event_json) do
        {type: "payment_declined", data: {id: "pay_123", metadata: {lago_payable_type: "PaymentRequest"}}}.to_json
      end

      it "dispatches to the payment request payment service" do
        allow(PaymentRequests::Payments::CheckoutComService).to receive(:call!).and_return(true)

        handle_event_service.call

        expect(PaymentRequests::Payments::CheckoutComService).to have_received(:call!).with(
          :update_payment_status,
          organization_id: organization.id,
          status: "Declined",
          amount_cents: nil,
          checkout_com_payment: an_object_having_attributes(id: "pay_123", status: "Declined")
        )
      end
    end

    context "with an unhandled event type" do
      let(:event_type) { "dispute_received" }

      it "ignores the event" do
        allow(Invoices::Payments::CheckoutComService).to receive(:call!)

        expect(handle_event_service.call).to be_success
        expect(Invoices::Payments::CheckoutComService).not_to have_received(:call!)
      end
    end
  end
end
