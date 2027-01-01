# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::Payments::GocardlessService do
  let(:customer) { create(:customer, payment_provider_code: code) }
  let(:organization) { customer.organization }
  let(:gocardless_payment_provider) { create(:gocardless_provider, organization:, code:) }
  let(:gocardless_customer) { create(:gocardless_customer, customer:) }
  let(:gocardless_client) { instance_double(GoCardlessPro::Client) }
  let(:gocardless_payments_service) { instance_double(GoCardlessPro::Services::PaymentsService) }
  let(:gocardless_mandates_service) { instance_double(GoCardlessPro::Services::MandatesService) }
  let(:gocardless_list_response) { instance_double(GoCardlessPro::ListResponse) }
  let(:code) { "gocardless_1" }

  let(:invoice) do
    create(
      :invoice,
      organization:,
      customer:,
      total_amount_cents: 200,
      currency: "EUR",
      ready_for_payment_processing: true
    )
  end

  describe ".call(:update_payment_status)" do
    let(:payment) do
      create(
        :payment,
        payable: invoice,
        provider_payment_id: "ch_123456",
        status: "pending_submission",
        payment_provider: gocardless_payment_provider
      )
    end

    before do
      payment
    end

    context "when payment belongs to another organization" do
      it "does not update the payment nor the invoice" do
        result = described_class.call(
          :update_payment_status,
          organization_id: create(:organization).id,
          provider_payment_id: "ch_123456",
          status: "paid_out"
        )

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(payment.reload.status).to eq("pending_submission")
        expect(invoice.reload.payment_status).not_to eq("succeeded")
      end
    end

    it "updates the payment and invoice payment_status" do
      result = described_class.call(
        :update_payment_status,
        organization_id: organization.id,
        provider_payment_id: "ch_123456",
        status: "paid_out"
      )

      expect(result).to be_success
      expect(result.payment.status).to eq("paid_out")
      expect(result.payment.payable_payment_status).to eq("succeeded")
      expect(result.invoice.reload).to have_attributes(
        payment_status: "succeeded",
        ready_for_payment_processing: false,
        total_paid_amount_cents: 200
      )
    end

    it "enqueues a SendWebhookJob for payment.succeeded" do
      expect do
        described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          provider_payment_id: "ch_123456",
          status: "paid_out"
        )
      end.to have_enqueued_job(SendWebhookJob).with("payment.succeeded", Payment)
    end

    it_behaves_like "syncs payment" do
      let(:service_call) do
        described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          provider_payment_id: "ch_123456",
          status: "paid_out"
        )
      end
    end

    context "when the customer has no accounting integration" do
      it "does not enqueue an accounting payment sync job" do
        expect do
          described_class.call(
            :update_payment_status,
            organization_id: organization.id,
            provider_payment_id: "ch_123456",
            status: "paid_out"
          )
        end.not_to have_enqueued_job(Integrations::Aggregator::Payments::CreateJob)
      end
    end

    context "when status is failed" do
      it "updates the payment and invoice status" do
        result = described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          provider_payment_id: "ch_123456",
          status: "failed"
        )

        expect(result).to be_success
        expect(result.payment.status).to eq("failed")
        expect(result.payment.payable_payment_status).to eq("failed")
        expect(result.invoice.reload).to have_attributes(
          payment_status: "failed",
          ready_for_payment_processing: true
        )
      end

      context "when the customer has an accounting integration syncing payments" do
        let(:integration) { create(:netsuite_integration, organization:, sync_payments: true) }
        let(:integration_customer) { create(:netsuite_customer, integration:, customer:) }

        before { integration_customer }

        it "does not enqueue an accounting payment sync job" do
          expect do
            described_class.call(
              :update_payment_status,
              organization_id: organization.id,
              provider_payment_id: "ch_123456",
              status: "failed"
            )
          end.not_to have_enqueued_job(Integrations::Aggregator::Payments::CreateJob)
        end
      end
    end

    context "when invoice is already payment_succeeded" do
      before { invoice.payment_succeeded! }

      it "does not update the status of invoice and payment" do
        result = described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          provider_payment_id: "ch_123456",
          status: "paid_out"
        )

        expect(result).to be_success
        expect(result.invoice.payment_status).to eq("succeeded")
      end
    end

    context "with invalid status" do
      it "does not update the payment_status of invoice" do
        result = described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          provider_payment_id: "ch_123456",
          status: "foo-bar"
        )

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages.keys).to include(:payable_payment_status)
        expect(result.error.messages[:payable_payment_status]).to include("value_is_invalid")
      end
    end

    it_behaves_like "a failure reported after a manual payment", :invoice do
      let(:provider) { create(:gocardless_provider, organization:) }
      let(:report) do
        {organization_id: organization.id, provider_payment_id: payment.provider_payment_id, status: "failed"}
      end
    end
  end
end
