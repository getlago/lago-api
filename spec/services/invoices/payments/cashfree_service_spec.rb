# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::Payments::CashfreeService do
  subject(:cashfree_service) do
    described_class.new.tap { it.instance_variable_set(:@invoice, invoice) }
  end

  let(:customer) { create(:customer, payment_provider_code: code) }
  let(:organization) { customer.organization }
  let(:cashfree_payment_provider) { create(:cashfree_provider, organization:, code:) }
  let(:cashfree_customer) { create(:cashfree_customer, customer:, payment_provider: cashfree_payment_provider) }
  let(:cashfree_client) { instance_double(LagoHttpClient::Client) }

  let(:code) { "cashfree_1" }

  let(:invoice) do
    create(
      :invoice,
      organization:,
      customer:,
      total_amount_cents: 1000,
      total_paid_amount_cents:,
      currency: "USD",
      ready_for_payment_processing: true
    )
  end

  let(:total_paid_amount_cents) { 0 }

  describe ".call(:update_payment_status)" do
    let(:payment) do
      create(
        :payment,
        payable: invoice,
        provider_payment_id: invoice.id,
        status: "pending",
        payment_provider: cashfree_payment_provider
      )
    end

    let(:cashfree_payment) do
      PaymentProviders::CashfreeProvider::CashfreePayment.new(
        id: invoice.id,
        status: "PAID",
        metadata: {}
      )
    end

    before do
      payment
    end

    it "updates the payment and invoice payment_status" do
      result = described_class.call(
        :update_payment_status,
        organization_id: organization.id,
        status: cashfree_payment.status,
        cashfree_payment:
      )

      expect(result).to be_success
      expect(result.payment.status).to eq("PAID")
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
          status: cashfree_payment.status,
          cashfree_payment:
        )
      end.to have_enqueued_job(SendWebhookJob).with("payment.succeeded", Payment)
    end

    context "when status is failed" do
      let(:cashfree_payment) do
        PaymentProviders::CashfreeProvider::CashfreePayment.new(
          id: invoice.id,
          status: "EXPIRED",
          metadata: {}
        )
      end

      it "updates the payment and invoice status" do
        result = described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          status: cashfree_payment.status,
          cashfree_payment:
        )

        expect(result).to be_success
        expect(result.payment.status).to eq("EXPIRED")
        expect(result.payment.payable_payment_status).to eq("failed")
        expect(result.invoice.reload).to have_attributes(
          payment_status: "failed",
          ready_for_payment_processing: true
        )
      end
    end

    context "when invoice is already payment_succeeded" do
      let(:cashfree_payment) do
        PaymentProviders::CashfreeProvider::CashfreePayment.new(
          id: invoice.id,
          status: %w[PARTIALLY_PAID PAID EXPIRED CANCELED].sample,
          metadata: {}
        )
      end

      before { invoice.payment_succeeded! }

      it "does not update the status of invoice and payment" do
        result = described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          status: cashfree_payment.status,
          cashfree_payment:
        )

        expect(result).to be_success
        expect(result.invoice.payment_status).to eq("succeeded")
      end
    end

    context "with invalid status" do
      let(:cashfree_payment) do
        PaymentProviders::CashfreeProvider::CashfreePayment.new(
          id: invoice.id,
          status: "foo-bar",
          metadata: {}
        )
      end

      it "does not update the payment_status of invoice" do
        result = described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          status: cashfree_payment.status,
          cashfree_payment:
        )

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages.keys).to include(:payable_payment_status)
        expect(result.error.messages[:payable_payment_status]).to include("value_is_invalid")
      end
    end

    context "when payment is not found and it is one time payment" do
      let(:payment) { nil }

      let(:cashfree_payment) do
        PaymentProviders::CashfreeProvider::CashfreePayment.new(
          id: invoice.id,
          status: "PAID",
          metadata: {payment_type: "one-time", lago_invoice_id: invoice.id}
        )
      end

      before do
        cashfree_payment_provider
        cashfree_customer
      end

      it "creates a payment and updates invoice payment status" do
        result = described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          status: cashfree_payment.status,
          cashfree_payment:
        )

        expect(result).to be_success
        expect(result.payment.status).to eq("PAID")
        expect(result.payment.payable_payment_status).to eq("succeeded")
        expect(result.invoice.reload).to have_attributes(
          payment_status: "succeeded",
          ready_for_payment_processing: false
        )
      end

      context "when the invoice snapshotted another connection with multi_connection" do
        let(:other_provider) { create(:cashfree_provider, organization:, code: "cashfree_2") }
        let(:cashfree_customer) { create(:cashfree_customer, customer:, payment_provider: other_provider) }

        before do
          organization.enable_feature_flag!(:multi_connection)
          create(:invoice_connection, invoice:, category: :payment, payment_provider_customer: cashfree_customer)
        end

        it "records the payment against the provider and connection of the snapshot" do
          result = described_class.call(
            :update_payment_status,
            organization_id: organization.id,
            status: cashfree_payment.status,
            cashfree_payment:
          )

          expect(result.payment).to have_attributes(
            payment_provider_id: other_provider.id,
            payment_provider_customer_id: cashfree_customer.id
          )
        end
      end

      context "when invoice belongs to another organization" do
        let(:other_organization) { create(:organization) }

        it "does not create a payment nor update the invoice" do
          result = nil

          expect do
            result = described_class.call(
              :update_payment_status,
              organization_id: other_organization.id,
              status: cashfree_payment.status,
              cashfree_payment:
            )
          end.not_to change(Payment, :count)

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::NotFoundFailure)
          expect(invoice.reload.payment_status).not_to eq("succeeded")
        end
      end
    end

    context "when existing payment belongs to another organization" do
      let(:other_organization) { create(:organization) }

      it "does not update the payment" do
        result = described_class.call(
          :update_payment_status,
          organization_id: other_organization.id,
          status: cashfree_payment.status,
          cashfree_payment:
        )

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(payment.reload.status).to eq("pending")
        expect(invoice.reload.payment_status).not_to eq("succeeded")
      end
    end
  end

  describe "#payment_url_params" do
    subject { cashfree_service.send(:payment_url_params, payment_intent) }

    let(:payment_intent) { create(:payment_intent, invoice:) }
    let(:expected_link_amount) { 10.0 } # 1000 cents / 100

    let(:expected_params) do
      {
        customer_details: {
          customer_phone: customer.phone || "9999999999",
          customer_email: customer.email,
          customer_name: customer.name
        },
        link_notify: {
          send_sms: false,
          send_email: false
        },
        link_meta: {
          upi_intent: true,
          return_url: cashfree_service.send(:success_redirect_url)
        },
        link_notes: {
          lago_customer_id: customer.id,
          lago_invoice_id: invoice.id,
          invoice_issuing_date: invoice.issuing_date.iso8601,
          payment_type: "one-time"
        },
        link_id: "#{SecureRandom.uuid}.#{invoice.payment_attempts}",
        link_amount: expected_link_amount,
        link_currency: invoice.currency.upcase,
        link_purpose: invoice.id,
        link_expiry_time: payment_intent.expires_at.iso8601,
        link_partial_payments: false,
        link_auto_reminders: false
      }
    end

    before do
      allow(SecureRandom).to receive(:uuid).and_return("test-uuid")
      allow(Time).to receive(:current).and_return(Time.parse("2023-01-01 12:00:00 UTC"))
      cashfree_payment_provider
    end

    context "when paid amount is not zero" do
      let(:total_paid_amount_cents) { 1 }
      let(:expected_link_amount) { 9.99 } # (1000 total - 1 paid) cents / 100

      it "return the payload" do
        expect(subject).to eq(expected_params)
      end
    end

    context "when paid amount is zero" do
      it "returns the payload" do
        expect(subject).to eq(expected_params)
      end
    end

    context "when the currency has three decimals" do
      let(:invoice) do
        create(
          :invoice,
          organization:,
          customer:,
          total_amount_cents: 12_345,
          total_paid_amount_cents:,
          currency: "KWD",
          ready_for_payment_processing: true
        )
      end

      it "sends the amount in the currency unit" do
        expect(subject[:link_amount]).to eq(12.345) # 12345 fils / 1000 fils per dinar
      end
    end

    context "when the currency has no decimals" do
      let(:invoice) do
        create(
          :invoice,
          organization:,
          customer:,
          total_amount_cents: 12_345,
          total_paid_amount_cents:,
          currency: "JPY",
          ready_for_payment_processing: true
        )
      end

      it "sends the amount in the currency unit" do
        expect(subject[:link_amount]).to eq(12_345.0) # 12345 yen, 1 subunit per yen
      end
    end

    context "when the currency has two decimals" do
      let(:invoice) do
        create(
          :invoice,
          organization:,
          customer:,
          total_amount_cents: 12_345,
          total_paid_amount_cents:,
          currency: "INR",
          ready_for_payment_processing: true
        )
      end

      it "sends the amount in the currency unit" do
        expect(subject[:link_amount]).to eq(123.45) # 12345 paise / 100
      end
    end
  end

  describe ".call(:generate_payment_url)" do
    subject(:result) { described_class.call(:generate_payment_url, invoice, payment_intent) }

    let(:payment_links_response) { Net::HTTPResponse.new("1.0", "200", "OK") }
    let(:payment_links_body) { {link_url: "https://payments-test.cashfree.com/links//U1mgll3c0e9g"}.to_json }
    let(:payment_intent) { create(:payment_intent) }

    before do
      cashfree_payment_provider
      cashfree_customer

      allow(LagoHttpClient::Client).to receive(:new)
        .and_return(cashfree_client)
      allow(cashfree_client).to receive(:post_with_response)
        .and_return(payment_links_response)
      allow(payment_links_response).to receive(:body)
        .and_return(payment_links_body)
    end

    it "generates payment url" do
      expect(result).to be_success
      expect(result.payment_url).to be_present
    end

    context "when Lago runs in production" do
      before { allow(Rails.env).to receive(:production?).and_return(true) }

      it "calls Cashfree's live host" do
        expect(result).to be_success
        expect(LagoHttpClient::Client).to have_received(:new).with(PaymentProviders::CashfreeProvider::LIVE_BASE_URL)
      end

      context "with a sandbox organization" do
        let(:customer) { create(:customer, organization: create(:organization, :sandbox), payment_provider_code: code) }

        it "calls Cashfree's sandbox host" do
          expect(result).to be_success
          expect(LagoHttpClient::Client).to have_received(:new).with(PaymentProviders::CashfreeProvider::SANDBOX_BASE_URL)
        end
      end
    end

    context "when payment url failed to generate" do
      let(:payment_links_response) { Net::HTTPResponse.new("1.0", "400", "Bad Request") }
      let(:payment_links_body) do
        {
          message: "Currency USD is not enabled",
          code: "link_post_failed",
          type: "invalid_request_error"
        }.to_json
      end

      before do
        cashfree_payment_provider
        cashfree_customer

        allow(LagoHttpClient::Client).to receive(:new)
          .and_return(cashfree_client)
        allow(cashfree_client).to receive(:post_with_response)
          .and_raise(::LagoHttpClient::HttpError.new(payment_links_response.code, payment_links_body, nil))
      end

      it "returns a third party error" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ThirdPartyFailure)
        expect(result.error.third_party).to eq("Cashfree")
        expect(result.error.error_message).to eq(payment_links_body)
      end
    end
  end
end
