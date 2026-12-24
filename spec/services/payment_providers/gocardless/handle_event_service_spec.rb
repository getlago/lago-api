# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Gocardless::HandleEventService do
  subject(:event_service) { described_class.new(payment_provider:, event_json:) }

  before_all do
    create_default(:organization)
  end

  let(:event_json) do
    path = Rails.root.join("spec/fixtures/gocardless/events.json")
    JSON.parse(File.read(path))["events"].first.to_json
  end

  let(:payment_service) { instance_double(Invoices::Payments::GocardlessService) }
  let(:service_result) { Invoices::Payments::GocardlessService::RESULTS.fetch(:update_payment_status).new }
  let(:payment_provider) { create(:gocardless_provider) }

  {"failed" => true, "cancelled" => false}.each do |action, refused|
    context "when a contract wallet payment is #{action}" do
      let(:payment_provider) { create(:gocardless_provider, organization:) }
      let(:provider) { payment_provider }
      let(:event_json) do
        {resource_type: "payments", action:, links: {payment: payment.provider_payment_id}, metadata:}.to_json
      end

      it_behaves_like "a failed contract wallet payment", refused:
    end
  end

  describe "#call" do
    context "when succeeded payment event" do
      it "routes the event to an other service" do
        allow(Invoices::Payments::GocardlessService).to receive(:call)
          .and_return(service_result)

        event_service.call

        expect(Invoices::Payments::GocardlessService).to have_received(:call)
          .with(:update_payment_status, organization_id: payment_provider.organization_id, provider_payment_id: "PM0068WBTXDQ0Q", status: "paid_out")
      end
    end

    context "when event metadata contains payable_type PaymentRequest" do
      let(:service_result) { PaymentRequests::Payments::GocardlessService::RESULTS.fetch(:update_payment_status).new }

      let(:event_json) do
        path = Rails.root.join("spec/fixtures/gocardless/events_payment_request.json")
        JSON.parse(File.read(path))["events"].first.to_json
      end

      it "routes the event to an other service" do
        allow(PaymentRequests::Payments::GocardlessService).to receive(:call)
          .and_return(service_result)

        event_service.call

        expect(PaymentRequests::Payments::GocardlessService).to have_received(:call)
          .with(:update_payment_status, organization_id: payment_provider.organization_id, provider_payment_id: "PM0068WBTXDQ0Q", status: "paid_out")
      end
    end

    context "when event metadata contains invalid payable_type" do
      let(:event_json) do
        path = Rails.root.join("spec/fixtures/gocardless/events_invalid_payable_type.json")
        JSON.parse(File.read(path))["events"].first.to_json
      end

      it "routes the event to an other service" do
        expect {
          event_service.call
        }.to raise_error(NameError, "Invalid lago_payable_type: InvalidPayableTypeName")
      end
    end

    context "when succeeded refund event" do
      let(:refund_service) { instance_double(CreditNotes::Refunds::GocardlessService) }
      let(:event_json) do
        path = Rails.root.join("spec/fixtures/gocardless/events_refund.json")
        JSON.parse(File.read(path))["events"].first.to_json
      end

      it "routes the event to an other service" do
        allow(CreditNotes::Refunds::GocardlessService).to receive(:new)
          .and_return(refund_service)
        allow(refund_service).to receive(:update_status)
          .and_return(service_result)

        event_service.call

        expect(CreditNotes::Refunds::GocardlessService).to have_received(:new)
        expect(refund_service).to have_received(:update_status)
          .with(hash_including(organization_id: payment_provider.organization_id))
      end
    end

    context "with mandate created event" do
      let(:event_json) do
        path = Rails.root.join("spec/fixtures/gocardless/events_mandate_created.json")
        JSON.parse(File.read(path))["events"].first.to_json
      end

      it "routes the event to MandateCreatedService" do
        allow(PaymentProviders::Gocardless::Webhooks::MandateCreatedService).to receive(:call)
          .and_return(service_result)

        event_service.call

        expect(PaymentProviders::Gocardless::Webhooks::MandateCreatedService).to have_received(:call)
          .with(payment_provider:, mandate_id: "index_ID_123")
      end
    end

    context "with mandate cancelled event from API" do
      let(:event_json) do
        path = Rails.root.join("spec/fixtures/gocardless/events_mandate_cancelled.json")
        JSON.parse(File.read(path))["events"].first.to_json
      end

      it "routes the event to MandateCancelledService" do
        allow(PaymentProviders::Gocardless::Webhooks::MandateCancelledService).to receive(:call)
          .and_return(service_result)

        event_service.call

        expect(PaymentProviders::Gocardless::Webhooks::MandateCancelledService).to have_received(:call)
          .with(payment_provider:, mandate_id: "index_ID_123")
      end
    end

    context "with mandate cancelled event from bank" do
      let(:event_json) do
        path = Rails.root.join("spec/fixtures/gocardless/events_mandate_cancelled_by_bank.json")
        JSON.parse(File.read(path))["events"].first.to_json
      end

      it "does not route the event to MandateCancelledService" do
        allow(PaymentProviders::Gocardless::Webhooks::MandateCancelledService).to receive(:call)
          .and_return(service_result)

        event_service.call

        expect(PaymentProviders::Gocardless::Webhooks::MandateCancelledService).not_to have_received(:call)
      end
    end
  end
end
