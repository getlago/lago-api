# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Flutterwave::HandleEventService do
  subject(:handle_event_service) { described_class.new(organization:, event_json:) }

  let_it_be(:organization) { create(:organization) }
  let(:event_json) { payload.to_json }

  let(:payload) do
    {
      event: "charge.completed",
      data: {
        id: 123456,
        status: "successful",
        amount: 100.0,
        currency: "USD",
        tx_ref: "lago_invoice_12345",
        meta: {
          lago_invoice_id: "12345",
          lago_payable_type: "Invoice"
        }
      }
    }
  end

  describe "#call" do
    context "when event is charge.completed" do
      it "calls the charge completed service" do
        allow(PaymentProviders::Flutterwave::Webhooks::ChargeCompletedService)
          .to receive(:call!)

        result = handle_event_service.call

        expect(PaymentProviders::Flutterwave::Webhooks::ChargeCompletedService)
          .to have_received(:call!)
          .with(organization_id: organization.id, event_json:)
        expect(result).to be_success
      end

      it "returns success even if the service raises an error" do
        allow(PaymentProviders::Flutterwave::Webhooks::ChargeCompletedService)
          .to receive(:call!).and_raise(StandardError.new("Service error"))

        expect { handle_event_service.call }.not_to raise_error
      end

      it "raises a transient HTTP error" do
        allow(PaymentProviders::Flutterwave::Webhooks::ChargeCompletedService)
          .to receive(:call!).and_raise(LagoHttpClient::HttpError.new(503, "", "https://api.flutterwave.com"))

        expect { handle_event_service.call }.to raise_error(LagoHttpClient::HttpError)
      end

      [Net::OpenTimeout, Errno::ENETUNREACH, Errno::EADDRNOTAVAIL, Errno::ECONNABORTED, Errno::EPIPE, Net::HTTPBadResponse].each do |error_class|
        it "raises a transient #{error_class}" do
          allow(PaymentProviders::Flutterwave::Webhooks::ChargeCompletedService)
            .to receive(:call!).and_raise(error_class)

          expect { handle_event_service.call }.to raise_error(error_class)
        end
      end

      it "raises a deadlock" do
        allow(PaymentProviders::Flutterwave::Webhooks::ChargeCompletedService)
          .to receive(:call!).and_raise(ActiveRecord::Deadlocked)

        expect { handle_event_service.call }.to raise_error(ActiveRecord::Deadlocked)
      end

      it "logs a 4xx HTTP error instead of raising it" do
        allow(Rails.logger).to receive(:error)
        allow(PaymentProviders::Flutterwave::Webhooks::ChargeCompletedService)
          .to receive(:call!).and_raise(LagoHttpClient::HttpError.new(401, "", "https://api.flutterwave.com"))

        expect { handle_event_service.call }.not_to raise_error
        expect(Rails.logger).to have_received(:error).with(/Flutterwave event processing error: HTTP 401/)
      end
    end

    context "when event is not supported" do
      let(:payload) do
        {
          event: "charge.failed",
          data: {}
        }
      end

      it "does not call any webhook service" do
        allow(PaymentProviders::Flutterwave::Webhooks::ChargeCompletedService)
          .to receive(:call!)

        result = handle_event_service.call

        expect(PaymentProviders::Flutterwave::Webhooks::ChargeCompletedService)
          .not_to have_received(:call!)
        expect(result).to be_success
      end
    end

    context "when event_json is invalid JSON" do
      let(:event_json) { "invalid json" }

      it "raises a JSON parse error" do
        expect { handle_event_service.call }.to raise_error(JSON::ParserError)
      end
    end

    context "when event key is missing" do
      let(:payload) do
        {
          data: {}
        }
      end

      it "does not call any webhook service" do
        allow(PaymentProviders::Flutterwave::Webhooks::ChargeCompletedService)
          .to receive(:call!)

        result = handle_event_service.call

        expect(PaymentProviders::Flutterwave::Webhooks::ChargeCompletedService)
          .not_to have_received(:call!)
        expect(result).to be_success
      end
    end
  end
end
