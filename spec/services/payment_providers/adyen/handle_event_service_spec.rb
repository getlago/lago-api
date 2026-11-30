# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Adyen::HandleEventService do
  subject(:event_service) { described_class.new(organization:, event_json:) }

  let_it_be(:organization) { create(:organization) }

  describe "#call" do
    let(:payment_service) { instance_double(Invoices::Payments::AdyenService) }
    let(:service_result) { Invoices::Payments::AdyenService::RESULTS.fetch(:update_payment_status).new }

    before do
      allow(Invoices::Payments::AdyenService).to receive(:call)
        .and_return(service_result)
      allow(PaymentProviderCustomers::AdyenService).to receive(:call)
        .and_return(service_result)
    end

    context "when succeeded authorisation event" do
      let(:event_json) do
        JSON.parse(event_response_json)["notificationItems"]
          .first&.dig("NotificationRequestItem").to_json
      end

      let(:event_response_json) do
        path = Rails.root.join("spec/fixtures/adyen/webhook_authorisation_response.json")
        File.read(path)
      end

      it "routes the event to an other service" do
        event_service.call

        expect(PaymentProviderCustomers::AdyenService).to have_received(:call).with(:preauthorise, any_args)
      end
    end

    context "when succeeded authorisation event for processed one-time payment" do
      let(:event_json) do
        JSON.parse(event_response_json)["notificationItems"]
          .first&.dig("NotificationRequestItem").to_json
      end

      let(:event_response_json) do
        path = Rails.root.join("spec/fixtures/adyen/webhook_authorisation_payment_response.json")
        File.read(path)
      end

      it "routes the event to an other service" do
        event_service.call

        expect(Invoices::Payments::AdyenService).to have_received(:call).with(:update_payment_status, any_args)
      end

      it "passes the amount value as a dedicated kwarg for the Payment row to use" do
        event_service.call

        expect(Invoices::Payments::AdyenService).to have_received(:call).with(
          :update_payment_status, hash_including(amount_cents: 71)
        )
      end

      it "passes the organization of the event so the payable lookup is scoped" do
        event_service.call

        expect(Invoices::Payments::AdyenService).to have_received(:call).with(
          :update_payment_status, hash_including(organization_id: organization.id)
        )
      end
    end

    context "when succeeded authorisation event for processed one-time payment belonging to a Payment Request" do
      let(:event_json) do
        JSON.parse(event_response_json)["notificationItems"]
          .first&.dig("NotificationRequestItem").to_json
      end

      let(:event_response_json) do
        path = Rails.root.join("spec/fixtures/adyen/webhook_authorisation_payment_response_payment_request.json")
        File.read(path)
      end

      before do
        allow(PaymentRequests::Payments::AdyenService).to receive(:call)
          .and_return(service_result)
      end

      it "routes the event to an other service" do
        event_service.call

        expect(PaymentRequests::Payments::AdyenService).to have_received(:call).with(:update_payment_status, any_args)
      end
    end

    context "when succeeded authorisation event for processed one-time payment belonging to an invalid payable type" do
      let(:event_json) do
        JSON.parse(event_response_json)["notificationItems"]
          .first&.dig("NotificationRequestItem").to_json
      end

      let(:event_response_json) do
        path = Rails.root.join("spec/fixtures/adyen/webhook_authorisation_payment_response_invalid_payable.json")
        File.read(path)
      end

      it "routes the event to an other service" do
        expect {
          event_service.call
        }.to raise_error(NameError, "Invalid lago_payable_type: InvalidPayableTypeName")
      end
    end

    context "when chargeback event" do
      let(:event_json) do
        JSON.parse(event_response_json)["notificationItems"]
          .first&.dig("NotificationRequestItem").to_json
      end

      let(:event_response_json) do
        path = Rails.root.join("spec/fixtures/adyen/chargeback_lost_event.json")
        File.read(path)
      end

      let(:customer) { create(:customer, organization:) }
      let(:invoice) { create(:invoice, organization:, customer:, status: :finalized, payment_status: :succeeded) }

      context "when the disputed payment exists" do
        before do
          create(:payment, payable: invoice, organization:, provider_payment_id: "9913333333333333")
        end

        it "marks the invoice payment dispute as lost" do
          result = event_service.call

          expect(result).to be_success
          expect(invoice.reload.payment_dispute_lost_at).to eq(Time.zone.parse("2020-03-13T11:35:42+01:00"))
        end
      end

      context "when the disputed payment is unknown" do
        it "ignores the event" do
          expect(event_service.call).to be_success
        end
      end

      context "when the event has no originalReference" do
        let(:event_json) do
          JSON.parse(event_response_json)["notificationItems"]
            .first.dig("NotificationRequestItem").except("originalReference").to_json
        end

        before do
          create(:payment, payable: invoice, organization:, provider_payment_id: nil)
        end

        it "ignores the event" do
          expect(event_service.call).to be_success
          expect(invoice.reload.payment_dispute_lost_at).to be_nil
        end
      end

      context "when the disputed invoice is not finalized" do
        let(:invoice) { create(:invoice, organization:, customer:, status: :draft) }

        before do
          create(:payment, payable: invoice, organization:, provider_payment_id: "9913333333333333")
        end

        it "raises a not disputable failure" do
          expect { event_service.call }.to raise_error(BaseService::MethodNotAllowedFailure) do |error|
            expect(error.code).to eq("not_disputable")
          end
        end
      end

      context "when the dispute is won" do
        let(:event_response_json) do
          path = Rails.root.join("spec/fixtures/adyen/chargeback_won_event.json")
          File.read(path)
        end

        before do
          create(:payment, payable: invoice, organization:, provider_payment_id: "9913333333333333")
        end

        it "leaves the invoice untouched" do
          expect(event_service.call).to be_success
          expect(invoice.reload.payment_dispute_lost_at).to be_nil
        end
      end
    end

    context "when succeeded refund event" do
      let(:refund_service) { instance_double(CreditNotes::Refunds::AdyenService) }

      let(:event_json) do
        JSON.parse(event_response_json)["notificationItems"]
          .first&.dig("NotificationRequestItem").to_json
      end

      let(:event_response_json) do
        path = Rails.root.join("spec/fixtures/adyen/webhook_refund_response.json")
        File.read(path)
      end

      before do
        allow(CreditNotes::Refunds::AdyenService).to receive(:new)
          .and_return(refund_service)
        allow(refund_service).to receive(:update_status)
          .and_return(service_result)
      end

      it "routes the event to an other service" do
        event_service.call

        expect(CreditNotes::Refunds::AdyenService).to have_received(:new)
        expect(refund_service).to have_received(:update_status)
          .with(hash_including(organization_id: organization.id, status: :succeeded))
      end
    end

    context "when succeeded refund failed event" do
      let(:refund_service) { instance_double(CreditNotes::Refunds::AdyenService) }
      let(:service_result) { BaseService::Result.new }

      let(:event_json) do
        JSON.parse(event_response_json)["notificationItems"]
          .first&.dig("NotificationRequestItem")
          &.merge("eventCode" => "REFUND_FAILED", "success" => "true").to_json
      end

      let(:event_response_json) do
        path = Rails.root.join("spec/fixtures/adyen/webhook_refund_response.json")
        File.read(path)
      end

      before do
        allow(CreditNotes::Refunds::AdyenService).to receive(:new)
          .and_return(refund_service)
        allow(refund_service).to receive(:update_status)
          .and_return(service_result)
      end

      it "routes the event to the refund service scoped to the organization" do
        event_service.call

        expect(refund_service).to have_received(:update_status)
          .with(hash_including(organization_id: organization.id, status: :failed))
      end
    end

    context "when succeeded cancellation event" do
      let(:event_json) do
        JSON.parse(event_response_json)["notificationItems"]
          .first&.dig("NotificationRequestItem").to_json
      end

      let(:event_response_json) do
        path = Rails.root.join("spec/fixtures/adyen/webhook_cancellation_response.json")
        File.read(path)
      end

      let(:invoice) { create(:invoice, organization:) }

      before do
        create(:payment, payable: invoice, organization:,
          provider_payment_id: "PSPREF123", payable_payment_status: :pending,
          status: "Authorised")
      end

      it "routes the event to the invoice payments service with originalReference" do
        event_service.call

        expect(Invoices::Payments::AdyenService).to have_received(:call).with(
          :update_payment_status,
          organization_id: organization.id,
          provider_payment_id: "PSPREF123",
          status: "Cancelled",
          metadata: {lago_payable_type: "Invoice"}
        )
      end
    end

    context "when cancellation event references a payment from another organization" do
      let(:event_json) do
        JSON.parse(event_response_json)["notificationItems"]
          .first&.dig("NotificationRequestItem").to_json
      end

      let(:event_response_json) do
        path = Rails.root.join("spec/fixtures/adyen/webhook_cancellation_response.json")
        File.read(path)
      end

      before do
        other_organization = create(:organization)
        invoice = create(:invoice, organization: other_organization, customer: create(:customer, organization: other_organization))
        create(:payment, payable: invoice, organization: other_organization,
          provider_payment_id: "PSPREF123", payable_payment_status: :pending,
          status: "Authorised")
      end

      it "does not route the event to a payment service" do
        event_service.call

        expect(Invoices::Payments::AdyenService).not_to have_received(:call)
      end
    end

    context "when failed cancellation event" do
      let(:event_json) do
        JSON.parse(event_response_json)["notificationItems"]
          .first&.dig("NotificationRequestItem")
          &.merge("success" => "false").to_json
      end

      let(:event_response_json) do
        path = Rails.root.join("spec/fixtures/adyen/webhook_cancellation_response.json")
        File.read(path)
      end

      it "does not route the event to a payment service" do
        event_service.call

        expect(Invoices::Payments::AdyenService).not_to have_received(:call)
      end
    end

    context "when cancellation event references an unknown payment" do
      let(:event_json) do
        JSON.parse(event_response_json)["notificationItems"]
          .first&.dig("NotificationRequestItem").to_json
      end

      let(:event_response_json) do
        path = Rails.root.join("spec/fixtures/adyen/webhook_cancellation_response.json")
        File.read(path)
      end

      it "does not route the event to a payment service" do
        event_service.call

        expect(Invoices::Payments::AdyenService).not_to have_received(:call)
      end
    end

    context "when cancellation event is for a payment request payment" do
      let(:event_json) do
        JSON.parse(event_response_json)["notificationItems"]
          .first&.dig("NotificationRequestItem").to_json
      end

      let(:event_response_json) do
        path = Rails.root.join("spec/fixtures/adyen/webhook_cancellation_response.json")
        File.read(path)
      end

      let(:customer) { create(:customer, organization:) }
      let(:payment_request) { create(:payment_request, organization:, customer:) }

      before do
        create(:payment, payable: payment_request, organization:, customer:,
          provider_payment_id: "PSPREF123", payable_payment_status: :pending,
          status: "Authorised")

        allow(PaymentRequests::Payments::AdyenService).to receive(:call)
          .and_return(service_result)
      end

      it "routes to the payment request payments service" do
        event_service.call

        expect(PaymentRequests::Payments::AdyenService).to have_received(:call).with(
          :update_payment_status,
          organization_id: organization.id,
          provider_payment_id: "PSPREF123",
          status: "Cancelled",
          metadata: {lago_payable_type: "PaymentRequest"}
        )
      end
    end

    context "when ignored event" do
      let(:refund_service) { instance_double(CreditNotes::Refunds::AdyenService) }
      let(:event_json) do
        JSON.parse(event_response_json)["notificationItems"]
          .first&.dig("NotificationRequestItem").to_json
      end

      %w[report_available recurring_contract offer_closed].each do |event_type|
        let(:event_response_json) do
          path = Rails.root.join("spec/fixtures/adyen/webhook_#{event_type}_response.json")
          File.read(path)
        end

        before do
          allow(CreditNotes::Refunds::AdyenService).to receive(:new)
            .and_return(refund_service)
          allow(refund_service).to receive(:update_status)
            .and_return(true)
        end

        it "does not route the event to an other service" do
          event_service.call

          expect(CreditNotes::Refunds::AdyenService).not_to have_received(:new)
          expect(refund_service).not_to have_received(:update_status)
        end
      end
    end
  end
end
