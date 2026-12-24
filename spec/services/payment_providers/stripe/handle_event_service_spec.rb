# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Stripe::HandleEventService do
  subject(:event_service) { described_class.new(organization:, event_json:) }

  let_it_be(:organization) { create(:organization) }

  let(:payment_service) { instance_double(Invoices::Payments::StripeService) }
  let(:service_result) { BaseService::Result.new }

  before do
    allow(Invoices::Payments::StripeService).to receive(:new)
      .and_return(payment_service)
    allow(payment_service).to receive(:update_payment_status)
      .and_return(service_result)
  end

  context "when setup intent event" do
    let(:event_json) do
      get_stripe_fixtures("webhooks/setup_intent_succeeded.json")
    end

    before do
      allow(PaymentProviders::Stripe::Webhooks::SetupIntentSucceededService).to receive(:call)
        .and_return(service_result)
    end

    it "routes the event to an other service" do
      result = event_service.call

      expect(result).to be_success

      expect(PaymentProviders::Stripe::Webhooks::SetupIntentSucceededService).to have_received(:call)
    end
  end

  context "when customer updated event" do
    let(:event_json) do
      get_stripe_fixtures("webhooks/customer_updated.json")
    end

    before do
      allow(PaymentProviders::Stripe::Webhooks::CustomerUpdatedService).to receive(:call)
        .and_return(service_result)
    end

    it "routes the event to an other service" do
      result = event_service.call

      expect(result).to be_success

      expect(PaymentProviders::Stripe::Webhooks::CustomerUpdatedService).to have_received(:call)
    end
  end

  context "when payment method detached event" do
    let(:event_json) { get_stripe_fixtures("webhooks/payment_method_detached.json") }

    before do
      allow(PaymentProviderCustomers::StripeService).to receive(:call)
        .and_return(service_result)
    end

    it "routes the event to an other service" do
      result = event_service.call

      expect(result).to be_success

      expect(PaymentProviderCustomers::StripeService).to have_received(:call).with(:delete_payment_method, any_args)
    end
  end

  context "when refund updated event" do
    let(:refund_service) { instance_double(CreditNotes::Refunds::StripeService) }

    let(:event_json) do
      get_stripe_fixtures("webhooks/charge_refund_updated.json")
    end

    before do
      allow(CreditNotes::Refunds::StripeService).to receive(:new)
        .and_return(refund_service)
      allow(refund_service).to receive(:update_status)
        .and_return(service_result)
    end

    it "routes the event to an other service" do
      result = event_service.call

      expect(result).to be_success

      expect(CreditNotes::Refunds::StripeService).to have_received(:new)
      expect(refund_service).to have_received(:update_status)
        .with(hash_including(organization_id: organization.id))
    end
  end

  context "when refund updated event is unknown to lago" do
    let(:invoice) { create(:invoice, organization:) }
    let(:metadata) { {lago_invoice_id: invoice.id} }

    let(:event_json) do
      get_stripe_fixtures("webhooks/charge_refund_updated.json") do |event|
        event[:livemode] = true
        event[:data][:object][:metadata] = metadata
      end
    end

    context "when its metadata has only lago_invoice_id of the organization" do
      it "ignores the refund" do
        result = event_service.call

        expect(result).to be_success
        expect(Refund.count).to eq(0)
      end
    end

    context "when its metadata has lago_credit_note_id" do
      let(:metadata) { {lago_invoice_id: invoice.id, lago_credit_note_id: SecureRandom.uuid} }

      it "returns a not found failure" do
        result = event_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.message).to eq("stripe_refund_not_found")
        expect(Refund.count).to eq(0)
      end
    end
  end

  context "when event does not match an expected event type" do
    let(:event_json) do
      {
        id: "foo",
        type: "invalid",
        data: {
          object: {id: "foo"}
        }
      }.to_json
    end

    it "returns an empty result" do
      result = event_service.call

      expect(result).to be_success

      expect(Invoices::Payments::StripeService).not_to have_received(:new)
      expect(payment_service).not_to have_received(:update_payment_status)
    end
  end
end
