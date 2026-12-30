# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentRequests::Payments::AdyenService do
  let_it_be(:organization) { create_default(:organization) }
  let(:customer) { create(:customer, payment_provider_code: code) }
  let(:adyen_payment_provider) { create(:adyen_provider, organization:, code:) }
  let(:adyen_customer) { create(:adyen_customer, customer:, payment_provider: adyen_payment_provider) }
  let(:adyen_client) { instance_double(Adyen::Client) }
  let(:payments_api) { Adyen::PaymentsApi.new(adyen_client, 70) }
  let(:checkout) { Adyen::Checkout.new(adyen_client, 70) }
  let(:payments_response) { generate(:adyen_payments_response) }
  let(:payment_methods_response) { generate(:adyen_payment_methods_response) }
  let(:code) { "adyen_1" }
  let(:currency) { "USD" }
  let(:invoice_1_amount_cents) { 200 }
  let(:invoice_2_amount_cents) { 599 }

  let(:payment_request) do
    create(
      :payment_request,
      organization:,
      customer:,
      amount_cents: invoice_1_amount_cents + invoice_2_amount_cents,
      amount_currency: currency,
      invoices: [invoice_1, invoice_2]
    )
  end

  let(:invoice_1) do
    create(
      :invoice,
      organization:,
      customer:,
      total_amount_cents: invoice_1_amount_cents,
      currency:,
      ready_for_payment_processing: true
    )
  end

  let(:invoice_2) do
    create(
      :invoice,
      organization:,
      customer:,
      total_amount_cents: invoice_2_amount_cents,
      currency:,
      ready_for_payment_processing: true
    )
  end

  describe ".call(:generate_payment_url)" do
    let(:payment_links_api) { Adyen::PaymentLinksApi.new(adyen_client, 70) }
    let(:payment_links_response) { generate(:adyen_payment_links_response) }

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
      freeze_time do
        described_class.call(:generate_payment_url, payment_request)

        expect(payment_links_api)
          .to have_received(:payment_links)
          .with(
            {
              amount: {
                currency: "USD",
                value: 799
              },
              applicationInfo: {
                externalPlatform: {integrator: "Lago", name: "Lago"},
                merchantApplication: {name: "Lago"}
              },
              expiresAt: Time.current + 70.days,
              merchantAccount: adyen_payment_provider.merchant_account,
              metadata: {
                lago_customer_id: customer.id,
                lago_payable_id: payment_request.id,
                lago_payable_type: "PaymentRequest",
                payment_type: "one-time"
              },
              recurringProcessingModel: "UnscheduledCardOnFile",
              reference: "Overdue invoices",
              returnUrl: adyen_payment_provider.success_redirect_url,
              shopperEmail: customer.email,
              shopperReference: customer.external_id,
              storePaymentMethodMode: "enabled"
            }
          )
      end
    end

    context "when the payment request is in a currency with more decimals on Adyen" do
      let(:currency) { "HUF" }
      let(:invoice_1_amount_cents) { 20_000 }
      let(:invoice_2_amount_cents) { 30_000 }

      it "sends the amount in Adyen minor units" do
        described_class.call(:generate_payment_url, payment_request)

        expect(payment_links_api).to have_received(:payment_links)
          .with(hash_including(amount: {currency: "HUF", value: 5_000_000})) # 50_000 * 100
      end
    end

    context "when the payment request is in a currency with fewer decimals on Adyen" do
      let(:currency) { "IDR" }
      let(:invoice_1_amount_cents) { 1_000_000 }
      let(:invoice_2_amount_cents) { 234_500 }

      it "sends the amount in Adyen minor units" do
        described_class.call(:generate_payment_url, payment_request)

        expect(payment_links_api).to have_received(:payment_links)
          .with(hash_including(amount: {currency: "IDR", value: 12_345})) # 1_234_500 / 100
      end
    end

    context "when the payment request is in a currency with the same decimals on Adyen" do
      let(:currency) { "EUR" }
      let(:invoice_1_amount_cents) { 400 }
      let(:invoice_2_amount_cents) { 600 }

      it "sends the amount unchanged" do
        described_class.call(:generate_payment_url, payment_request)

        expect(payment_links_api).to have_received(:payment_links)
          .with(hash_including(amount: {currency: "EUR", value: 1_000}))
      end
    end

    context "with an error on Adyen" do
      before do
        allow(payment_links_api).to receive(:payment_links)
          .and_raise(Adyen::AdyenError.new(nil, nil, "error"))
      end

      it "returns a failed result" do
        result = described_class.call(:generate_payment_url, payment_request)

        expect(result).not_to be_success

        expect(result.error).to be_a(BaseService::ThirdPartyFailure)
        expect(result.error.third_party).to eq("Adyen")
        expect(result.error.error_message).to eq("error")
      end
    end
  end

  describe ".call(:update_payment_status)" do
    subject(:result) do
      described_class.call(
        :update_payment_status, organization_id: organization.id, provider_payment_id:, status:
      )
    end

    let(:status) { "Authorised" }

    let(:payment) do
      create(
        :payment,
        :adyen_payment,
        payable: payment_request,
        provider_payment_id:,
        status: "Pending"
      )
    end

    let(:provider_payment_id) { "ch_123456" }

    before do
      payment
    end

    {"Refused" => true, "failed" => true, "Cancelled" => false}.each do |response, refused|
      context "when Adyen reports #{response} for a credit purchase" do
        let(:status) { response }

        it_behaves_like "a failed payment request with a credit purchase", refused:
      end
    end

    context "when one-time payment references a payment request from another organization" do
      it "does not create a payment" do
        result = nil

        expect do
          result = described_class.call(
            :update_payment_status,
            organization_id: create(:organization).id,
            provider_payment_id: "psp_new",
            status: "succeeded",
            metadata: {lago_payable_id: payment_request.id, lago_payable_type: "PaymentRequest", payment_type: "one-time"}
          )
        end.not_to change(Payment, :count)

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(payment_request.reload).not_to be_payment_succeeded
      end
    end

    context "when payment belongs to another organization" do
      subject(:result) do
        described_class.call(
          :update_payment_status, organization_id: create(:organization).id, provider_payment_id:, status:
        )
      end

      it "does not update the payment nor the payment request" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(payment.reload.status).to eq("Pending")
        expect(payment_request.reload).not_to be_payment_succeeded
      end
    end

    it "updates the payment, payment_request and invoices payment_status" do
      expect(result).to be_success
      expect(result.payment.status).to eq(status)

      expect(result.payable.reload).to be_payment_succeeded
      expect(result.payment.payable_payment_status).to eq("succeeded")
      expect(result.payable.ready_for_payment_processing).to eq(false)

      expect(invoice_1.reload).to be_payment_succeeded
      expect(invoice_1.ready_for_payment_processing).to eq(false)
      expect(invoice_2.reload).to be_payment_succeeded
      expect(invoice_2.ready_for_payment_processing).to eq(false)
    end

    it "does not send payment requested email" do
      expect { result }.not_to have_enqueued_mail(PaymentRequestMailer, :requested)
    end

    context "when the payment request belongs to a dunning campaign" do
      let(:customer) do
        create(
          :customer,
          payment_provider_code: code,
          last_dunning_campaign_attempt: 3,
          last_dunning_campaign_attempt_at: Time.zone.now
        )
      end

      let(:payment_request) do
        create(
          :payment_request,
          organization:,
          customer:,
          amount_cents: 799,
          amount_currency: "USD",
          invoices: [invoice_1, invoice_2],
          dunning_campaign: create(:dunning_campaign)
        )
      end

      it "resets the customer dunning campaign counters for the payment request currency" do
        expect { result && customer.reload }
          .to change(customer, :last_dunning_campaign_attempt).to(0)
          .and change(customer, :last_dunning_campaign_attempt_at).to(nil)
          .and change(customer, :dunning_currency_attempts).to({"USD" => 0})

        expect(result).to be_success
      end

      context "when status is failed" do
        let(:status) { "failed" }

        it "doest not reset the customer dunning campaign counters" do
          expect { result && customer.reload }
            .to not_change(customer, :last_dunning_campaign_attempt)
            .and not_change { customer.last_dunning_campaign_attempt_at&.to_i }

          expect(result).to be_success
        end
      end
    end

    context "when status is failed" do
      let(:status) { "Refused" }

      it "updates the payment, payment_request and invoices status" do
        expect(result).to be_success
        expect(result.payment.status).to eq(status)
        expect(result.payment.payable_payment_status).to eq("failed")

        expect(result.payable.reload).to be_payment_failed
        expect(result.payable.ready_for_payment_processing).to eq(true)

        expect(invoice_1.reload).to be_payment_failed
        expect(invoice_1.ready_for_payment_processing).to eq(true)

        expect(invoice_2.reload).to be_payment_failed
        expect(invoice_2.ready_for_payment_processing).to eq(true)

        expect(invoice_1.total_paid_amount_cents).to eq(0)
        expect(invoice_2.total_paid_amount_cents).to eq(0)
      end

      it "sends a payment requested email" do
        expect { result }.to have_enqueued_mail(PaymentRequestMailer, :requested)
          .with(params: {payment_request:}, args: [])
      end
    end

    context "when payment_request and invoices is already payment_succeeded" do
      let(:status) do
        %w[Authorised SentForSettle SettleScheduled Settled Refunded].sample
      end

      before do
        payment_request.payment_succeeded!
        invoice_1.payment_succeeded!
        invoice_2.payment_succeeded!
      end

      it "does not update the status of invoices, payment_request and payment" do
        expect { result }
          .to not_change { invoice_1.reload.payment_status }
          .and not_change { invoice_2.reload.payment_status }
          .and not_change { payment_request.reload.payment_status }
          .and not_change { payment.reload.status }

        expect(result).to be_success
      end

      it "does not send payment requested email" do
        expect { result }.not_to have_enqueued_mail(PaymentRequestMailer, :requested)
      end
    end

    context "when a failed webhook arrives after the invoices were already paid through another path" do
      let(:status) { "Refused" }

      before do
        payment_request.payment_failed!
        invoice_1.payment_succeeded!
        invoice_2.payment_succeeded!
      end

      it "leaves already-succeeded invoices untouched" do
        expect { result }
          .to not_change { invoice_1.reload.payment_status }
          .and not_change { invoice_2.reload.payment_status }

        expect(result).to be_success
        expect(invoice_1.reload).to be_payment_succeeded
        expect(invoice_2.reload).to be_payment_succeeded
      end
    end

    context "with invalid status" do
      let(:status) { "invalid-status" }

      it "does not update the payment_status of payment_request, invoices and payment" do
        expect { result }
          .to not_change { payment_request.reload.payment_status }
          .and not_change { invoice_1.reload.payment_status }
          .and not_change { invoice_2.reload.payment_status }
          .and not_change { payment.reload.status }
      end

      it "returns an error" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages.keys).to include(:payable_payment_status)
        expect(result.error.messages[:payable_payment_status]).to include("value_is_invalid")
      end

      it "does not send payment requested email" do
        expect { result }.not_to have_enqueued_mail(PaymentRequestMailer, :requested)
      end
    end

    context "when payment is not found and it is one time payment" do
      let(:payment) { nil }
      let(:status) { "succeeded" }

      before do
        adyen_payment_provider
        adyen_customer
      end

      it "creates a payment and updates payment request and invoices payment status" do
        result = described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          provider_payment_id:,
          status:,
          metadata: {
            lago_payable_id: payment_request.id,
            lago_payable_type: "PaymentRequest",
            payment_type: "one-time"
          }
        )

        expect(result).to be_success
        expect(result.payment.status).to eq(status)
        expect(result.payment.payable_payment_status).to eq("succeeded")

        expect(result.payable).to be_payment_succeeded
        expect(result.payable.ready_for_payment_processing).to eq(false)

        expect(invoice_1.reload).to be_payment_succeeded
        expect(invoice_1.ready_for_payment_processing).to eq(false)

        expect(invoice_2.reload).to be_payment_succeeded
        expect(invoice_2.ready_for_payment_processing).to eq(false)

        expect(invoice_1.total_paid_amount_cents).to eq(invoice_1.total_amount_cents)
        expect(invoice_2.total_paid_amount_cents).to eq(invoice_2.total_amount_cents)
      end

      context "when the invoices snapshotted another connection with multi_connection" do
        let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
        let(:customer) { create(:customer, organization:, payment_provider_code: code) }
        let(:other_provider) { create(:adyen_provider, organization:, code: "adyen_2") }
        let(:adyen_customer) { create(:adyen_customer, customer:, payment_provider: other_provider) }

        before do
          [invoice_1, invoice_2].each do |invoice|
            create(:invoice_connection, invoice:, category: :payment, payment_provider_customer: adyen_customer)
          end
        end

        it "records the payment against the provider and connection of the snapshot" do
          result = described_class.call(
            :update_payment_status,
            organization_id: organization.id,
            provider_payment_id:,
            status:,
            metadata: {lago_payable_id: payment_request.id, lago_payable_type: "PaymentRequest", payment_type: "one-time"}
          )

          expect(result.payment).to have_attributes(
            payment_provider_id: other_provider.id,
            payment_provider_customer_id: adyen_customer.id
          )
        end
      end
    end
  end
end
