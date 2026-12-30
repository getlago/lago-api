# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentRequests::Payments::CashfreeService do
  let_it_be(:organization) { create_default(:organization) }
  let(:customer) { create(:customer, payment_provider_code: code) }
  let(:cashfree_payment_provider) { create(:cashfree_provider, organization:, code:) }
  let(:cashfree_customer) { create(:cashfree_customer, customer:, payment_provider: cashfree_payment_provider) }
  let(:cashfree_client) { instance_double(LagoHttpClient::Client) }

  let(:code) { "cashfree_1" }

  let(:payment_request) do
    create(
      :payment_request,
      organization:,
      customer:,
      amount_cents: 799,
      amount_currency: "USD",
      invoices: [invoice_1, invoice_2]
    )
  end

  let(:invoice_1) do
    create(
      :invoice,
      organization:,
      customer:,
      total_amount_cents: 200,
      currency: "USD",
      ready_for_payment_processing: true
    )
  end

  let(:invoice_2) do
    create(
      :invoice,
      organization:,
      customer:,
      total_amount_cents: 599,
      currency: "USD",
      ready_for_payment_processing: true
    )
  end

  describe ".call(:update_payment_status)" do
    let(:payment) do
      create(
        :payment,
        :cashfree_payment,
        payable: payment_request,
        provider_payment_id: payment_request.id,
        status: "pending"
      )
    end

    let(:cashfree_payment) do
      PaymentProviders::CashfreeProvider::CashfreePayment.new(
        id: payment_request.id,
        status: "PAID",
        metadata: {}
      )
    end

    let(:result) do
      described_class.call(
        :update_payment_status,
        organization_id: organization.id,
        status: cashfree_payment.status,
        cashfree_payment:
      )
    end

    before do
      payment
    end

    context "when payment belongs to another organization" do
      let(:result) do
        described_class.call(
          :update_payment_status,
          organization_id: create(:organization).id,
          status: cashfree_payment.status,
          cashfree_payment:
        )
      end

      it "does not update the payment nor the payment request" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(payment.reload.status).to eq("pending")
        expect(payment_request.reload).not_to be_payment_succeeded
      end
    end

    context "when one-time payment references a payment request from another organization" do
      let(:payment) { nil }
      let(:cashfree_payment) do
        PaymentProviders::CashfreeProvider::CashfreePayment.new(
          id: payment_request.id,
          status: "PAID",
          metadata: {payment_type: "one-time", lago_payable_id: payment_request.id}
        )
      end

      it "does not create a payment" do
        expect do
          described_class.call(
            :update_payment_status,
            organization_id: create(:organization).id,
            status: cashfree_payment.status,
            cashfree_payment:
          )
        end.not_to change(Payment, :count)

        expect(payment_request.reload).not_to be_payment_succeeded
      end
    end

    it "updates the payment and invoice payment_status" do
      expect(result).to be_success

      expect(result.payable.reload).to be_payment_succeeded
      expect(result.payment.payable_payment_status).to eq("succeeded")
      expect(result.payable.ready_for_payment_processing).to eq(false)

      expect(invoice_1.reload).to be_payment_succeeded
      expect(invoice_1.ready_for_payment_processing).to eq(false)
      expect(invoice_2.reload).to be_payment_succeeded
      expect(invoice_2.ready_for_payment_processing).to eq(false)

      expect(result.payment.status).to eq("PAID")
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
        let(:cashfree_payment) do
          PaymentProviders::CashfreeProvider::CashfreePayment.new(
            id: payment_request.id,
            status: "EXPIRED",
            metadata: {}
          )
        end

        it "doest not reset the customer dunning campaign counters" do
          expect { result && customer.reload }
            .to not_change(customer, :last_dunning_campaign_attempt)
            .and not_change { customer.last_dunning_campaign_attempt_at&.to_i }

          expect(result).to be_success
        end
      end
    end

    context "when status is failed" do
      let(:cashfree_payment) do
        PaymentProviders::CashfreeProvider::CashfreePayment.new(
          id: payment_request.id,
          status: "EXPIRED",
          metadata: {}
        )
      end

      it "updates the payment, payment_request and invoices status" do
        result = described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          status: cashfree_payment.status,
          cashfree_payment:
        )

        expect(result).to be_success
        expect(result.payment.status).to eq("EXPIRED")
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
        expect { result }
          .to have_enqueued_mail(PaymentRequestMailer, :requested)
          .with(params: {payment_request:}, args: [])
      end
    end

    context "when payment_request and invoices is already payment_succeeded" do
      let(:cashfree_payment) do
        PaymentProviders::CashfreeProvider::CashfreePayment.new(
          id: payment_request.id,
          status: %w[PARTIALLY_PAID PAID EXPIRED CANCELED].sample,
          metadata: {}
        )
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
      let(:cashfree_payment) do
        PaymentProviders::CashfreeProvider::CashfreePayment.new(
          id: payment_request.id,
          status: "EXPIRED",
          metadata: {}
        )
      end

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
      let(:cashfree_payment) do
        PaymentProviders::CashfreeProvider::CashfreePayment.new(
          id: payment_request.id,
          status: "foo-bar",
          metadata: {}
        )
      end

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

      let(:cashfree_payment) do
        PaymentProviders::CashfreeProvider::CashfreePayment.new(
          id: payment_request.id,
          status: "PAID",
          metadata: {
            payment_type: "one-time",
            lago_payable_id: payment_request.id,
            lago_payable_type: "PaymentRequest"
          }
        )
      end

      before do
        cashfree_payment_provider
        cashfree_customer
      end

      it "creates a payment and updates invoice payment status" do
        expect(result).to be_success
        expect(result.payment.status).to eq("PAID")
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
        let(:other_provider) { create(:cashfree_provider, organization:, code: "cashfree_2") }
        let(:cashfree_customer) { create(:cashfree_customer, customer:, payment_provider: other_provider) }

        before do
          [invoice_1, invoice_2].each do |invoice|
            create(:invoice_connection, invoice:, category: :payment, payment_provider_customer: cashfree_customer)
          end
        end

        it "records the payment against the provider and connection of the snapshot" do
          expect(result.payment).to have_attributes(
            payment_provider_id: other_provider.id,
            payment_provider_customer_id: cashfree_customer.id
          )
        end
      end
    end
  end

  describe ".call(:generate_payment_url)" do
    let(:payment_links_response) { Net::HTTPResponse.new("1.0", "200", "OK") }

    before do
      cashfree_payment_provider
      cashfree_customer

      allow(LagoHttpClient::Client).to receive(:new)
        .and_return(cashfree_client)
      allow(cashfree_client).to receive(:post_with_response)
        .and_return(payment_links_response)
      allow(payment_links_response).to receive(:body)
        .and_return({link_url: "https://payments-test.cashfree.com/links//U1mgll3c0e9g"}.to_json)
    end

    it "generates payment url" do
      result = described_class.call(:generate_payment_url, payment_request)

      expect(result.payment_url).to be_present
    end

    context "when Lago runs in production" do
      before { allow(Rails.env).to receive(:production?).and_return(true) }

      it "calls Cashfree's live host" do
        expect(described_class.call(:generate_payment_url, payment_request)).to be_success
        expect(LagoHttpClient::Client).to have_received(:new).with(PaymentProviders::CashfreeProvider::LIVE_BASE_URL)
      end

      context "with a sandbox organization" do
        let(:organization) { create(:organization, :sandbox) }
        let(:customer) { create(:customer, organization:, payment_provider_code: code) }

        it "calls Cashfree's sandbox host" do
          expect(described_class.call(:generate_payment_url, payment_request)).to be_success
          expect(LagoHttpClient::Client).to have_received(:new).with(PaymentProviders::CashfreeProvider::SANDBOX_BASE_URL)
        end
      end
    end

    context "with a payment request of 12345 subunits" do
      let(:payment_request) do
        create(
          :payment_request,
          organization:,
          customer:,
          amount_cents: 12_345,
          amount_currency: currency,
          invoices: [invoice]
        )
      end

      let(:invoice) do
        create(
          :invoice,
          organization:,
          customer:,
          total_amount_cents: 12_345,
          currency:,
          ready_for_payment_processing: true
        )
      end

      context "when the currency has two decimals" do
        let(:currency) { "INR" }

        it "sends the amount in major units" do
          described_class.call(:generate_payment_url, payment_request)

          expect(cashfree_client).to have_received(:post_with_response)
            .with(hash_including(link_amount: 123.45, link_currency: "INR"), anything) # 12345 paise / 100
        end
      end

      context "when the currency has no decimals" do
        let(:currency) { "JPY" }

        it "sends the amount in major units" do
          described_class.call(:generate_payment_url, payment_request)

          expect(cashfree_client).to have_received(:post_with_response)
            .with(hash_including(link_amount: 12_345.0, link_currency: "JPY"), anything) # 12345 yen, 1 subunit per yen
        end
      end

      context "when the currency has three decimals" do
        let(:currency) { "KWD" }

        it "sends the amount in major units" do
          described_class.call(:generate_payment_url, payment_request)

          expect(cashfree_client).to have_received(:post_with_response)
            .with(hash_including(link_amount: 12.345, link_currency: "KWD"), anything) # 12345 fils / 1000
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
        allow(LagoHttpClient::Client).to receive(:new)
          .and_return(cashfree_client)
        allow(cashfree_client).to receive(:post_with_response)
          .and_raise(::LagoHttpClient::HttpError.new(payment_links_response.code, payment_links_body, nil))
      end

      it "returns a third party error" do
        result = described_class.call(:generate_payment_url, payment_request)

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ThirdPartyFailure)
        expect(result.error.third_party).to eq("Cashfree")
        expect(result.error.error_message).to eq(payment_links_body)
      end
    end
  end
end
