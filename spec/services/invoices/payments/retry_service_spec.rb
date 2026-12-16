# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::Payments::RetryService do
  subject(:retry_service) { described_class.new(invoice:) }

  let(:invoice) { create(:invoice, customer:, status: "finalized", organization: customer.organization) }
  let(:customer) { create(:customer, payment_provider:) }
  let(:payment_provider) { "stripe" }

  describe "#call" do
    it "enqueues a job to create a new stripe payment" do
      expect do
        retry_service.call
      end.to have_enqueued_job(Invoices::Payments::CreateJob).with(invoice:, payment_provider: payment_provider.to_sym, payment_method_params: {})
    end

    context "when the organization is deactivated" do
      include_context "with self-serve enabled"

      let(:customer) { create(:customer, organization: create(:organization, :deactivated), payment_provider:) }

      it "refuses the retry without enqueuing a payment" do
        result = nil

        expect { result = retry_service.call }.not_to have_enqueued_job(Invoices::Payments::CreateJob)
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("organization_deactivated")
      end
    end

    context "with gocardless payment provider" do
      let(:payment_provider) { "gocardless" }

      it "enqueues a job to create a gocardless payment" do
        expect do
          retry_service.call
        end.to have_enqueued_job(Invoices::Payments::CreateJob).with(invoice:, payment_provider: payment_provider.to_sym, payment_method_params: {})
      end
    end

    context "when the payment method chosen is a shared payment token row" do
      subject(:retry_service) { described_class.new(invoice:, payment_method_params: {payment_method_type: "provider", payment_method_id: token_row.id}) }

      let(:token_row) { create(:payment_method, customer:, provider_method_type: "shared_payment_token", provider_method_id: "spt_used") }

      it "returns an error without enqueuing a payment" do
        result = nil

        expect { result = retry_service.call }.not_to have_enqueued_job(Invoices::Payments::CreateJob)
        expect(result).not_to be_success
        expect(result.error.messages[:payment_method]).to eq(["invalid_payment_method"])
      end
    end

    context "when invoice does not exist" do
      let(:invoice) { nil }

      it "returns an error" do
        result = retry_service.call

        expect(result).not_to be_success
        expect(result.error.error_code).to eq("invoice_not_found")
      end
    end

    context "when invoice payment status is already succeeded" do
      let(:invoice) do
        create(
          :invoice,
          customer:,
          status: "finalized",
          payment_status: "succeeded",
          organization: customer.organization
        )
      end

      it "returns an error" do
        result = retry_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
        expect(result.error.code).to eq("invalid_status")
      end
    end

    context "when invoice status is draft" do
      let(:invoice) do
        create(:invoice, customer:, payment_status: "pending", status: "draft", organization: customer.organization)
      end

      it "returns an error" do
        result = retry_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
        expect(result.error.code).to eq("invalid_status")
      end
    end

    context "when the invoice is a failed credit purchase" do
      let(:invoice) do
        create(:invoice, :credit_purchase, customer:, status: "failed", tax_status: "failed", total_amount_cents: 0, organization: customer.organization)
      end

      it "refuses it without requesting a payment" do
        result = nil

        expect { result = retry_service.call }.not_to have_enqueued_job(Invoices::Payments::CreateJob)
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
        expect(result.error.code).to eq("invalid_status")
      end
    end

    context "when the invoice is a finalized credit purchase" do
      let(:invoice) do
        create(:invoice, :credit_purchase, customer:, status: "finalized", payment_status: "failed", organization: customer.organization)
      end

      it "requests the payment" do
        expect { retry_service.call }.to have_enqueued_job(Invoices::Payments::CreateJob)
      end
    end

    context "when the invoice is a failed subscription invoice" do
      let(:invoice) { create(:invoice, :subscription, customer:, status: "failed", organization: customer.organization) }

      it "requests the payment as before" do
        expect { retry_service.call }.to have_enqueued_job(Invoices::Payments::CreateJob)
      end
    end

    context "when invoice is not ready for payment processing" do
      let(:invoice) do
        create(
          :invoice,
          customer:,
          status: "finalized",
          payment_status: "failed",
          ready_for_payment_processing: false
        )
      end

      it "returns an error" do
        result = retry_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
        expect(result.error.code).to eq("payment_processor_is_currently_handling_payment")
      end
    end

    context "when the payment method is validated" do
      subject(:retry_service) { described_class.new(invoice:, payment_method_params:, validate_payment_method: true) }

      let(:payment_method) { create(:payment_method, customer:, organization: customer.organization) }

      [
        {payment_method_type: "foo"},
        {payment_method_type: "manual", payment_method_id: :payment_method},
        {payment_method_type: "provider", payment_method_id: SecureRandom.uuid},
        {payment_method_id: :payment_method}
      ].each do |params|
        context "with #{params}" do
          let(:payment_method_params) { params.transform_values { (it == :payment_method) ? payment_method.id : it } }

          it "refuses it without creating a payment" do
            result = nil

            expect { result = retry_service.call }.not_to have_enqueued_job(Invoices::Payments::CreateJob)
            expect(result).not_to be_success
            expect(result.error.messages).to eq(payment_method: ["invalid_payment_method"])
          end
        end
      end

      context "with a payment method of the customer" do
        let(:payment_method_params) { {payment_method_type: "provider", payment_method_id: payment_method.id} }

        it "enqueues a job to create the payment with it" do
          expect { retry_service.call }
            .to have_enqueued_job(Invoices::Payments::CreateJob)
            .with(invoice:, payment_provider: payment_provider.to_sym, payment_method_params:)
        end
      end

      context "with a payment method of another payment connection" do
        let(:customer) { create(:customer, payment_provider:, organization: create(:organization, feature_flags: ["multi_connection"])) }
        let(:gocardless_customer) { create(:gocardless_customer, customer:, is_default: false) }
        let(:payment_method) { create(:payment_method, customer:, organization: customer.organization, payment_provider_customer: gocardless_customer) }
        let(:payment_method_params) { {payment_method_type: "provider", payment_method_id: payment_method.id} }

        before { create(:stripe_customer, customer:) }

        it "refuses it without creating a payment" do
          result = nil

          expect { result = retry_service.call }.not_to have_enqueued_job(Invoices::Payments::CreateJob)
          expect(result).not_to be_success
          expect(result.error.messages).to eq(payment_method: ["invalid_payment_method"])
        end
      end

      context "without a payment method override" do
        let(:payment_method_params) { nil }

        it "enqueues a job to create the payment" do
          expect { retry_service.call }.to have_enqueued_job(Invoices::Payments::CreateJob)
        end
      end
    end

    context "with a connection code" do
      subject(:retry_service) { described_class.new(invoice:, payment_method_params:, validate_payment_method: true, connection_code:) }

      let(:customer) { create(:customer, payment_provider:, organization: create(:organization, feature_flags: ["multi_connection"])) }
      let(:stripe_customer) { create(:stripe_customer, customer:, payment_provider: create(:stripe_provider, organization: customer.organization), is_default: true) }
      let(:gocardless_customer) do
        create(:gocardless_customer, customer:, payment_provider: create(:gocardless_provider, organization: customer.organization, code: "gocardless_eu"))
      end
      let(:payment_method_params) { nil }
      let(:connection_code) { "gocardless_eu" }

      before do
        create(:invoice_connection, invoice:, category: :payment, payment_provider_customer: stripe_customer)
        gocardless_customer
      end

      it "collects the invoice through that connection" do
        expect { retry_service.call }
          .to have_enqueued_job(Invoices::Payments::CreateJob)
          .with(invoice:, payment_provider: :gocardless, payment_method_params: nil)

        expect(invoice.reload.payment_provider_customer).to eq(gocardless_customer)
      end

      context "when the invoice has no payment connection snapshot" do
        before { invoice.payment_connection.destroy! }

        it "snapshots the connection" do
          expect { retry_service.call }.to change(InvoiceConnection, :count).by(1)

          expect(invoice.reload.payment_connection.payment_provider_customer).to eq(gocardless_customer)
        end
      end

      context "with a payment method of that connection" do
        let(:payment_method) { create(:payment_method, customer:, organization: customer.organization, payment_provider_customer: gocardless_customer) }
        let(:payment_method_params) { {payment_method_type: "provider", payment_method_id: payment_method.id} }

        it "enqueues a job to create the payment with it" do
          expect { retry_service.call }
            .to have_enqueued_job(Invoices::Payments::CreateJob)
            .with(invoice:, payment_provider: :gocardless, payment_method_params:)
        end
      end

      context "with a payment method of the invoice's current connection" do
        let(:payment_method) { create(:payment_method, customer:, organization: customer.organization, payment_provider_customer: stripe_customer) }
        let(:payment_method_params) { {payment_method_type: "provider", payment_method_id: payment_method.id} }

        it "refuses it and keeps the invoice's connection" do
          result = nil

          expect { result = retry_service.call }.not_to have_enqueued_job(Invoices::Payments::CreateJob)
          expect(result.error.messages).to eq(payment_method: ["invalid_payment_method"])
          expect(invoice.reload.payment_provider_customer).to eq(stripe_customer)
        end
      end

      context "when the code matches no connection of the customer" do
        let(:connection_code) { "unknown" }

        it "returns a validation error and keeps the invoice's connection" do
          result = nil

          expect { result = retry_service.call }.not_to have_enqueued_job(Invoices::Payments::CreateJob)
          expect(result.error.messages).to eq(connection_code: ["connection_not_found"])
          expect(invoice.reload.payment_provider_customer).to eq(stripe_customer)
        end
      end

      context "when the code belongs to a connection of another customer" do
        before do
          gocardless_customer.discard!
          create(:gocardless_customer, customer: create(:customer, organization: customer.organization), code: "gocardless_eu")
        end

        it "returns a validation error" do
          expect(retry_service.call.error.messages).to eq(connection_code: ["connection_not_found"])
        end
      end

      context "when the payment cannot be retried" do
        let(:invoice) { create(:invoice, customer:, status: "finalized", payment_status: "succeeded", organization: customer.organization) }

        it "returns an error and keeps the invoice's connection" do
          expect(retry_service.call.error.code).to eq("invalid_status")
          expect(invoice.reload.payment_provider_customer).to eq(stripe_customer)
        end
      end

      context "when multi_connection is disabled" do
        let(:customer) { create(:customer, payment_provider:) }

        it "returns a forbidden error without creating a payment" do
          result = nil

          expect { result = retry_service.call }.not_to have_enqueued_job(Invoices::Payments::CreateJob)
          expect(result.error).to be_a(BaseService::ForbiddenFailure)
          expect(invoice.reload.payment_connection.payment_provider_customer).to eq(stripe_customer)
        end
      end
    end

    context "when no payment provider" do
      let(:payment_provider) { nil }

      it "delivers an error webhook" do
        expect { retry_service.call }
          .to enqueue_job(SendWebhookJob)
          .with(
            "invoice.payment_failure",
            invoice,
            error_details: {code: "customer_must_have_payment_provider"}
          ).on_queue(webhook_queue)
      end

      context "when the invoice is collected manually through the manual connection" do
        let(:customer) { create(:customer, payment_provider:, organization: create(:organization, feature_flags: ["multi_connection"])) }

        before do
          manual_connection = create(:manual_payment_provider_customer, customer:, is_default: true)
          create(:invoice_connection, invoice:, category: :payment, payment_provider_customer: manual_connection)
        end

        it "neither enqueues a payment nor delivers an error webhook" do
          expect { retry_service.call }
            .to not_have_enqueued_job(Invoices::Payments::CreateJob)
            .and not_have_enqueued_job(SendWebhookJob)
        end
      end
    end
  end
end
