# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentRequests::CreateService, :premium do
  subject(:create_service) { described_class.new(organization:, params:) }

  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:membership) { create(:membership) }
  let_it_be(:customer, refind: true) { create(:customer, organization:) }

  let(:first_invoice) do
    create(:invoice, customer:, payment_overdue: true, total_amount_cents: 200, total_paid_amount_cents: 100)
  end

  let(:second_invoice) do
    create(:invoice, customer:, payment_overdue: true, total_amount_cents: 500, total_paid_amount_cents: 200)
  end

  let(:params) do
    {
      external_customer_id: customer.external_id,
      email: "john.doe@example.com",
      lago_invoice_ids: [first_invoice.id, second_invoice.id]
    }
  end

  describe "#call" do
    let(:amount_cents) do
      first_invoice.total_amount_cents + second_invoice.total_amount_cents -
        first_invoice.total_paid_amount_cents - second_invoice.total_paid_amount_cents
    end

    context "when organization is not premium" do
      before do
        allow(License).to receive(:premium?).and_return(false)
      end

      it "returns forbidden failure" do
        result = create_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
      end
    end

    context "when the organization is deactivated" do
      include_context "with self-serve enabled"

      let(:organization) { create(:organization, :deactivated) }
      let(:customer) { create(:customer, organization:) }

      it "refuses the payment request" do
        result = nil

        expect { result = create_service.call }.not_to change(PaymentRequest, :count)
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("organization_deactivated")
      end
    end

    context "when customer does not exist" do
      before { params[:external_customer_id] = "non-existing-id" }

      it "returns not found failure" do
        result = create_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("customer")
      end
    end

    context "when invoices are not found" do
      before { params[:lago_invoice_ids] = [] }

      it "returns not found failure" do
        result = create_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("invoice")
      end
    end

    context "when the invoices are deleted" do
      before do
        first_invoice.update!(status: :deleted)
        second_invoice.update!(status: :deleted)
      end

      it "returns not found failure" do
        result = create_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("invoice")
      end
    end

    context "when invoices are not overdue" do
      before { first_invoice.update!(payment_overdue: false) }

      it "returns not allowed failure" do
        result = create_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
        expect(result.error.code).to eq("invoices_not_overdue")
      end
    end

    context "when invoices have different currencies" do
      before { second_invoice.update!(currency: "USD") }

      it "returns not allowed failure" do
        result = create_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
        expect(result.error.code).to eq("invoices_have_different_currencies")
      end
    end

    context "when invoices have different billing entities" do
      let(:other_billing_entity) { create(:billing_entity, organization:) }

      before { second_invoice.update!(billing_entity: other_billing_entity) }

      it "returns not allowed failure" do
        result = create_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
        expect(result.error.code).to eq("invoices_have_different_billing_entities")
      end
    end

    context "with multi_connection" do
      let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
      let(:customer) { create(:customer, organization:) }
      let(:first_invoice) do
        create(:invoice, customer:, organization:, payment_overdue: true, total_amount_cents: 200, total_paid_amount_cents: 100)
      end
      let(:second_invoice) do
        create(:invoice, customer:, organization:, payment_overdue: true, total_amount_cents: 500, total_paid_amount_cents: 200)
      end
      let(:stripe_customer) { create(:stripe_customer, customer:) }
      let(:gocardless_customer) { create(:gocardless_customer, customer:) }

      context "when the invoices are collected through different payment connections" do
        before do
          create(:invoice_connection, invoice: first_invoice, category: :payment, payment_provider_customer: stripe_customer)
          create(:invoice_connection, invoice: second_invoice, category: :payment, payment_provider_customer: gocardless_customer)
        end

        it "returns a forbidden failure" do
          result = create_service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ForbiddenFailure)
          expect(result.error.code).to eq("invoices_have_different_payment_connections")
        end

        context "when multi_connection is disabled" do
          let(:organization) { create(:organization) }

          it "creates the payment request" do
            expect(create_service.call).to be_success
          end
        end
      end

      context "when the invoices are collected through the same payment connection" do
        before do
          create(:invoice_connection, invoice: first_invoice, category: :payment, payment_provider_customer: gocardless_customer)
          create(:invoice_connection, invoice: second_invoice, category: :payment, payment_provider_customer: gocardless_customer)
        end

        it "creates the payment request" do
          expect(create_service.call).to be_success
        end

        context "with a payment method of that connection" do
          let(:payment_method) { create(:payment_method, customer:, payment_provider_customer: gocardless_customer) }

          before { params[:payment_method] = {payment_method_type: "provider", payment_method_id: payment_method.id} }

          it "creates the payment request" do
            result = create_service.call

            expect(result).to be_success
            expect(result.payment_method).to eq(payment_method)
          end
        end

        context "with a payment method of another connection" do
          let(:payment_method) { create(:payment_method, customer:, payment_provider_customer: stripe_customer) }

          before { params[:payment_method] = {payment_method_type: "provider", payment_method_id: payment_method.id} }

          it "returns a validation failure" do
            result = create_service.call

            expect(result).not_to be_success
            expect(result.error).to be_a(BaseService::ValidationFailure)
            expect(result.error.messages[:payment_method]).to eq(["invalid_payment_method"])
          end

          context "when multi_connection is disabled" do
            let(:organization) { create(:organization) }

            it "creates the payment request" do
              expect(create_service.call).to be_success
            end
          end
        end
      end
    end

    context "when invoices are not ready for payment processing" do
      before { first_invoice.update!(ready_for_payment_processing: false) }

      it "returns not allowed failure" do
        result = create_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
        expect(result.error.code).to eq("invoices_not_ready_for_payment_processing")
      end
    end

    context "when invoices sync to different accounting connections" do
      let(:netsuite_customer) { create(:netsuite_customer, customer:) }
      let(:xero_customer) { create(:xero_customer, customer:, is_default: false) }
      let(:first_invoice_connection) { xero_customer }

      before do
        organization.update!(feature_flags: ["multi_connection"])
        netsuite_customer

        create(:invoice_connection, invoice: first_invoice, category: :accounting,
          payment_provider_customer: nil, integration_customer: first_invoice_connection)
        create(:invoice_connection, invoice: second_invoice, category: :accounting,
          payment_provider_customer: nil, integration_customer: netsuite_customer)
      end

      it "returns a validation failure" do
        result = create_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("invoices_have_different_accounting_connections")
      end

      it "does not create a payment request" do
        expect { create_service.call }.not_to change { customer.payment_requests.count }
      end

      context "when one invoice skipped the accounting connection" do
        let(:first_invoice_connection) { nil }

        it "returns a validation failure" do
          result = create_service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ForbiddenFailure)
          expect(result.error.code).to eq("invoices_have_different_accounting_connections")
        end
      end

      context "when both invoices snapshotted the same connection" do
        let(:first_invoice_connection) { netsuite_customer }

        it "creates a payment request" do
          expect { create_service.call }.to change { customer.payment_requests.count }.by(1)
        end
      end

      context "when multi_connection is disabled" do
        before { organization.update!(feature_flags: []) }

        it "creates a payment request" do
          expect { create_service.call }.to change { customer.payment_requests.count }.by(1)
        end
      end
    end

    context "when a payment method is provided" do
      let(:payment_method) { create(:payment_method, organization:, customer:) }

      before { params[:payment_method] = payment_method_params }

      context "when the payment method belongs to the customer" do
        let(:payment_method_params) do
          {payment_method_type: "provider", payment_method_id: payment_method.id}
        end

        it "creates the payment request and forwards the payment method" do
          allow(PaymentRequests::Payments::CreateService).to receive(:call_async).and_call_original

          result = create_service.call

          expect(result).to be_success
          expect(result.payment_method).to eq(payment_method)
          expect(PaymentRequests::Payments::CreateService).to have_received(:call_async)
            .with(payable: result.payment_request, payment_method_params:)
        end
      end

      context "when the payment method type is manual" do
        let(:payment_method_params) { {payment_method_type: "manual"} }

        it "creates the payment request" do
          result = create_service.call

          expect(result).to be_success
          expect(result.payment_method).to be_nil
        end
      end

      context "when the payment method type is invalid" do
        let(:payment_method_params) do
          {payment_method_type: "invalid", payment_method_id: payment_method.id}
        end

        it "returns a validation failure" do
          result = create_service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages[:payment_method]).to eq(["invalid_payment_method"])
        end

        it "does not create a payment request" do
          expect { create_service.call }.not_to change(PaymentRequest, :count)
        end
      end

      context "when the payment method type is manual but an id is provided" do
        let(:payment_method_params) do
          {payment_method_type: "manual", payment_method_id: payment_method.id}
        end

        it "returns a validation failure" do
          result = create_service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages[:payment_method]).to eq(["invalid_payment_method"])
        end
      end

      context "when the payment method does not exist" do
        let(:payment_method_params) do
          {payment_method_type: "provider", payment_method_id: SecureRandom.uuid}
        end

        it "returns a validation failure" do
          result = create_service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages[:payment_method]).to eq(["invalid_payment_method"])
        end

        it "does not create a payment request" do
          expect { create_service.call }.not_to change(PaymentRequest, :count)
        end
      end

      context "when the payment method belongs to another customer of the organization" do
        let(:other_customer) { create(:customer, organization:) }
        let(:other_payment_method) { create(:payment_method, organization:, customer: other_customer) }
        let(:payment_method_params) do
          {payment_method_type: "provider", payment_method_id: other_payment_method.id}
        end

        it "returns a validation failure" do
          result = create_service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages[:payment_method]).to eq(["invalid_payment_method"])
        end

        it "does not enqueue a payment creation" do
          allow(PaymentRequests::Payments::CreateService).to receive(:call_async).and_call_original

          create_service.call

          expect(PaymentRequests::Payments::CreateService).not_to have_received(:call_async)
        end
      end
    end

    it "creates a payment request" do
      expect { create_service.call }.to change { customer.payment_requests.count }.by(1)
    end

    it "assigns the invoices to the created payment request" do
      result = create_service.call

      expect(result.payment_request.invoices.count).to eq(2)
    end

    it "delivers a webhook" do
      create_service.call
      expect(SendWebhookJob).to have_been_enqueued.with("payment_request.created", PaymentRequest)
    end

    it "creates a payment for the payment request" do
      allow(PaymentRequests::Payments::CreateService).to receive(:call_async).and_call_original

      result = create_service.call

      expect(PaymentRequests::Payments::CreateService).to have_received(:call_async).with(payable: result.payment_request, payment_method_params: {})
    end

    context "when Payments::CreateService returns an error" do
      before { customer.update!(payment_provider: nil) }

      it "sends an email to the customer" do
        expect do
          create_service.call
        end.to have_enqueued_job(SendEmailJob)
      end
    end

    it "returns the payment request" do
      dunning_campaign = create(:dunning_campaign, organization:)
      result = described_class.call(organization:, params:, dunning_campaign:)

      expect(result.payment_request).to be_a(PaymentRequest)
      expect(result.payment_request).to have_attributes(
        organization:,
        customer:,
        dunning_campaign:,
        amount_cents:,
        amount_currency: "EUR",
        email: "john.doe@example.com"
      )
    end

    context "with offset amounts from credit notes" do
      it "deducts finalized offset amounts from total" do
        create(:credit_note, invoice: first_invoice, customer:, offset_amount_cents: 50,
          credit_amount_cents: 0, refund_amount_cents: 0, total_amount_cents: 50, status: :finalized)
        create(:credit_note, invoice: second_invoice, customer:, offset_amount_cents: 100,
          credit_amount_cents: 0, refund_amount_cents: 0, total_amount_cents: 100, status: :finalized)

        result = create_service.call
        expect(result).to be_success
        expect(result.payment_request.amount_cents).to eq(250) # 400 - 50 - 100
      end

      it "ignores draft credit note offsets" do
        create(:credit_note, invoice: first_invoice, customer:, offset_amount_cents: 50,
          credit_amount_cents: 0, refund_amount_cents: 0, total_amount_cents: 50, status: :draft)

        result = create_service.call
        expect(result.payment_request.amount_cents).to eq(400) # Draft not counted
      end

      it "only deducts finalized offsets when both draft and finalized exist" do
        create(:credit_note, invoice: first_invoice, customer:, offset_amount_cents: 30,
          credit_amount_cents: 0, refund_amount_cents: 0, total_amount_cents: 30, status: :finalized)
        create(:credit_note, invoice: second_invoice, customer:, offset_amount_cents: 80,
          credit_amount_cents: 0, refund_amount_cents: 0, total_amount_cents: 80, status: :draft)

        result = create_service.call
        expect(result.payment_request.amount_cents).to eq(370) # 400 - 30
      end

      it "excludes invoice when fully offset by credit notes" do
        first_invoice.update!(total_amount_cents: 200, total_paid_amount_cents: 0)
        create(:credit_note, invoice: first_invoice, customer:, offset_amount_cents: 200,
          credit_amount_cents: 0, refund_amount_cents: 0, total_amount_cents: 200, status: :finalized)

        result = create_service.call
        expect(result.payment_request.amount_cents).to eq(300) # Second invoice only: 500 - 200
      end

      it "deducts only offset amounts, not credit or refund amounts" do
        create(:credit_note, invoice: first_invoice, customer:, offset_amount_cents: 25,
          credit_amount_cents: 25, refund_amount_cents: 0, total_amount_cents: 50, status: :finalized)

        result = create_service.call
        expect(result.payment_request.amount_cents).to eq(375) # 400 - 25 (not - 50)
      end

      it "sums multiple offset amounts on same invoice" do
        create(:credit_note, invoice: first_invoice, customer:, offset_amount_cents: 20,
          credit_amount_cents: 0, refund_amount_cents: 0, total_amount_cents: 20, status: :finalized)
        create(:credit_note, invoice: first_invoice, customer:, offset_amount_cents: 30,
          credit_amount_cents: 0, refund_amount_cents: 0, total_amount_cents: 30, status: :finalized)

        result = create_service.call
        expect(result.payment_request.amount_cents).to eq(350) # 400 - 20 - 30
      end
    end
  end
end
