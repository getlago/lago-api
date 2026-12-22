# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::Payments::AdyenService do
  subject(:adyen_service) do
    described_class.new.tap { it.instance_variable_set(:@invoice, invoice) }
  end

  let(:customer) { create(:customer, payment_provider_code: code) }
  let(:organization) { customer.organization }
  let(:adyen_payment_provider) { create(:adyen_provider, organization:, code:) }
  let(:adyen_customer) { create(:adyen_customer, customer:, payment_provider: adyen_payment_provider) }
  let(:adyen_client) { instance_double(Adyen::Client) }
  let(:payments_api) { Adyen::PaymentsApi.new(adyen_client, 70) }
  let(:payment_links_api) { Adyen::PaymentLinksApi.new(adyen_client, 70) }
  let(:payment_links_response) { generate(:adyen_payment_links_response) }
  let(:checkout) { Adyen::Checkout.new(adyen_client, 70) }
  let(:payments_response) { generate(:adyen_payments_response) }
  let(:payment_methods_response) { generate(:adyen_payment_methods_response) }
  let(:code) { "adyen_1" }

  let(:invoice) do
    create(
      :invoice,
      organization:,
      customer:,
      total_amount_cents:,
      total_paid_amount_cents:,
      currency:,
      ready_for_payment_processing: true
    )
  end

  let(:total_amount_cents) { 1000 }
  let(:total_paid_amount_cents) { 0 }
  let(:currency) { "USD" }

  describe ".call(:update_payment_status)" do
    let(:payment) do
      create(
        :payment,
        payable: invoice,
        provider_payment_id: "ch_123456",
        status: "Pending",
        payment_provider: adyen_payment_provider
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
          status: "Authorised"
        )

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(payment.reload.status).to eq("Pending")
        expect(invoice.reload.payment_status).not_to eq("succeeded")
      end
    end

    it "updates the payment and invoice payment_status" do
      result = described_class.call(
        :update_payment_status,
        organization_id: organization.id,
        provider_payment_id: "ch_123456",
        status: "Authorised"
      )

      expect(result).to be_success
      expect(result.payment.status).to eq("Authorised")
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
          status: "Authorised"
        )
      end.to have_enqueued_job(SendWebhookJob).with("payment.succeeded", Payment)
    end

    it_behaves_like "syncs payment" do
      let(:service_call) do
        described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          provider_payment_id: "ch_123456",
          status: "Authorised"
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
            status: "Authorised"
          )
        end.not_to have_enqueued_job(Integrations::Aggregator::Payments::CreateJob)
      end
    end

    context "when a credit purchase fails" do
      let(:invoice) { create(:invoice, :credit_purchase, organization:, customer:, total_amount_cents:, currency:) }

      it "records a declined charge" do
        described_class.call!(:update_payment_status, organization_id: organization.id, provider_payment_id: payment.provider_payment_id, status: "Refused")

        expect(invoice.reload).to be_credit_purchase_payment_refused
      end

      it "keeps a cancellation separate from a decline" do
        described_class.call!(:update_payment_status, organization_id: organization.id, provider_payment_id: payment.provider_payment_id, status: "Cancelled")

        expect(invoice.reload).to be_payment_failed
        expect(invoice).not_to be_credit_purchase_payment_refused
      end
    end

    context "when status is failed" do
      it "updates the payment and invoice status" do
        result = described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          provider_payment_id: "ch_123456",
          status: "Refused"
        )

        expect(result).to be_success
        expect(result.payment.status).to eq("Refused")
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
              status: "Refused"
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
          status: %w[Authorised SentForSettle SettleScheduled Settled Refunded].sample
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

    context "when payment is not found and it is one time payment" do
      let(:payment) { nil }

      before do
        adyen_payment_provider
        adyen_customer
      end

      it "creates a payment and updates invoice payment status" do
        result = described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          provider_payment_id: "ch_123456",
          status: "succeeded",
          metadata: {lago_invoice_id: invoice.id, payment_type: "one-time"}
        )

        expect(result).to be_success
        expect(result.payment.status).to eq("succeeded")
        expect(result.payment.payable_payment_status).to eq("succeeded")
        expect(result.invoice.reload).to have_attributes(
          payment_status: "succeeded",
          ready_for_payment_processing: false
        )
      end

      context "when the invoice snapshotted another connection with multi_connection" do
        let(:other_provider) { create(:adyen_provider, organization:, code: "adyen_2") }
        let(:adyen_customer) { create(:adyen_customer, customer:, payment_provider: other_provider) }

        before do
          organization.enable_feature_flag!(:multi_connection)
          create(:invoice_connection, invoice:, category: :payment, payment_provider_customer: adyen_customer)
        end

        it "records the payment against the provider and connection of the snapshot" do
          result = described_class.call(
            :update_payment_status,
            organization_id: organization.id,
            provider_payment_id: "ch_123456",
            status: "succeeded",
            metadata: {lago_invoice_id: invoice.id, payment_type: "one-time"}
          )

          expect(result.payment).to have_attributes(
            payment_provider_id: other_provider.id,
            payment_provider_customer_id: adyen_customer.id
          )
        end
      end
    end

    context "when the one time payment references an invoice of another organization" do
      let(:payment) { nil }
      let(:other_organization) { create(:organization) }

      before do
        adyen_payment_provider
        adyen_customer
      end

      it "does not create a payment and returns a not found failure" do
        result = described_class.call(
          :update_payment_status,
          organization_id: other_organization.id,
          provider_payment_id: "ch_123456",
          status: "succeeded",
          metadata: {lago_invoice_id: invoice.id, payment_type: "one-time"}
        )

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("invoice")
        expect(Payment.count).to eq(0)
        expect(invoice.reload).to have_attributes(
          payment_status: "pending",
          payment_attempts: 0,
          ready_for_payment_processing: true
        )
      end
    end
  end

  describe "#payment_url_params" do
    subject(:payment_url_params) { adyen_service.send(:payment_url_params, payment_intent) }

    let(:payment_intent) { create(:payment_intent) }

    let(:expected_params) do
      {
        reference: invoice.number,
        amount: {
          value: invoice.total_due_amount_cents,
          currency: invoice.currency.upcase
        },
        merchantAccount: adyen_payment_provider.merchant_account,
        returnUrl: adyen_service.__send__(:success_redirect_url),
        shopperReference: customer.external_id,
        storePaymentMethodMode: "enabled",
        recurringProcessingModel: "UnscheduledCardOnFile",
        expiresAt: payment_intent.expires_at.iso8601,
        metadata: {
          lago_customer_id: customer.id,
          lago_invoice_id: invoice.id,
          invoice_issuing_date: invoice.issuing_date.iso8601,
          invoice_type: invoice.invoice_type,
          payment_type: "one-time"
        },
        shopperEmail: customer.email
      }
    end

    before do
      adyen_payment_provider
      adyen_customer
    end

    context "when paid amount is not zero" do
      let(:total_paid_amount_cents) { 1 }

      it "return the payload" do
        freeze_time do
          expect(payment_url_params).to eq(expected_params)
        end
      end
    end

    context "when paid amount is zero" do
      it "returns the payload" do
        freeze_time do
          expect(payment_url_params).to eq(expected_params)
        end
      end
    end

    context "when customer has an email" do
      let(:customer) { create(:customer, payment_provider_code: code, email: "test@example.com") }

      it "includes the shopperEmail in the params" do
        expect(payment_url_params[:shopperEmail]).to eq("test@example.com")
      end
    end

    context "when customer does not have an email" do
      let(:customer) { create(:customer, payment_provider_code: code, email: nil) }

      it "does not include the shopperEmail in the params" do
        expect(payment_url_params).not_to have_key(:shopperEmail)
      end
    end
  end

  describe ".call(:generate_payment_url)" do
    let(:payment_intent) { create(:payment_intent) }

    before do
      adyen_payment_provider
      adyen_customer

      allow(Adyen::Client).to receive(:new)
        .and_return(adyen_client)
      allow(adyen_client).to receive(:checkout)
        .and_return(checkout)
      allow(checkout).to receive(:payment_links_api)
        .and_return(payment_links_api)
      allow(payment_links_api).to receive(:payment_links)
        .and_return(payment_links_response)
    end

    it "generates payment url" do
      described_class.call(:generate_payment_url, invoice, payment_intent)

      expect(payment_links_api).to have_received(:payment_links)
    end

    context "with an HUF invoice" do
      let(:currency) { "HUF" }
      let(:total_amount_cents) { 50_000 }

      it "sends the amount in Adyen minor units" do
        described_class.call(:generate_payment_url, invoice, payment_intent)

        expect(payment_links_api).to have_received(:payment_links)
          .with(hash_including(amount: {value: 5_000_000, currency: "HUF"}), anything) # 50_000 * 100
      end
    end

    context "with an IDR invoice" do
      let(:currency) { "IDR" }
      let(:total_amount_cents) { 1_234_500 }

      it "sends the amount in Adyen minor units" do
        described_class.call(:generate_payment_url, invoice, payment_intent)

        expect(payment_links_api).to have_received(:payment_links)
          .with(hash_including(amount: {value: 12_345, currency: "IDR"}), anything) # 1_234_500 / 100
      end
    end

    context "with an EUR invoice" do
      let(:currency) { "EUR" }

      it "sends the amount unchanged" do
        described_class.call(:generate_payment_url, invoice, payment_intent)

        expect(payment_links_api).to have_received(:payment_links)
          .with(hash_including(amount: {value: 1000, currency: "EUR"}), anything)
      end
    end

    context "with an error on Adyen" do
      before do
        allow(payment_links_api).to receive(:payment_links)
          .and_raise(Adyen::AdyenError.new(nil, nil, "error"))
      end

      it "returns a failed result" do
        result = described_class.call(:generate_payment_url, invoice, payment_intent)

        expect(result).not_to be_success

        expect(result.error).to be_a(BaseService::ThirdPartyFailure)
        expect(result.error.third_party).to eq("Adyen")
        expect(result.error.error_message).to eq("error")
      end
    end

    context "when Adyen refuses the payment link" do
      before do
        allow(payment_links_api).to receive(:payment_links)
          .and_return(generate(:adyen_payment_links_error_response))
      end

      it "returns a third-party failure, whose webhook the caller delivers" do
        result = nil

        expect { result = described_class.call(:generate_payment_url, invoice, payment_intent) }
          .not_to have_enqueued_job(SendWebhookJob)
        expect(result.error).to be_a(BaseService::ThirdPartyFailure)
        expect(result.error).to have_attributes(
          third_party: "Adyen",
          error_code: "validation",
          error_message: "There are no payment methods available for the given parameters."
        )
      end
    end
  end
end
