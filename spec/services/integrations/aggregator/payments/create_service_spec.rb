# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::Payments::CreateService do
  subject(:service_call) { described_class.call(payment:) }

  let(:service) { described_class.new(payment:) }
  let(:lago_client) { instance_double(LagoHttpClient::Client) }
  let(:endpoint) { "https://api.nango.dev/action/trigger" }
  let(:action_name) { "netsuite-create-payment" }
  let(:payment) { create(:payment, payable: invoice) }
  let(:invoice) { create(:invoice, customer:, organization:) }
  let(:integration_invoice) { create(:integration_resource, syncable: invoice, integration:) }
  let(:headers) do
    {
      "Connection-Id" => integration.connection_id,
      "Authorization" => "Bearer #{ENV["NANGO_SECRET_KEY"]}",
      "Provider-Config-Key" => "netsuite-tba"
    }
  end
  let(:params) do
    {
      "isDynamic" => true,
      "columns" => {
        "customer" => integration_customer.external_customer_id,
        "payment" => payment.amount_cents.div(100).to_f
      },
      "options" => {
        "ignoreMandatoryFields" => false
      },
      "type" => "customerpayment",
      "lines" => [
        {
          "lineItems" => [
            {
              "amount" => payment.amount_cents.div(100).to_f,
              "apply" => true,
              "doc" => integration_invoice.external_id
            }
          ],
          "sublistId" => "apply"
        }
      ]
    }
  end
  let(:integration) { create(:netsuite_integration, organization:) }
  let(:integration_customer) { create(:netsuite_customer, integration:, customer:) }

  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:customer) { create_default(:customer, organization:) }

  before do
    allow(LagoHttpClient::Client).to receive(:new)
      .with(endpoint, retries_on: [OpenSSL::SSL::SSLError])
      .and_return(lago_client)

    integration_customer
    integration.sync_payments = true
    integration.save!
    integration_invoice
    payment
  end

  describe "#call_async" do
    subject(:service_call_async) { described_class.new(payment:).call_async }

    context "when payment exists" do
      it "enqueues payment create job" do
        expect { service_call_async }.to enqueue_job(Integrations::Aggregator::Payments::CreateJob)
      end
    end

    context "when payment does not exist" do
      let(:payment) { nil }

      it "returns an error" do
        result = service_call_async

        expect(result).not_to be_success
        expect(result.error.error_code).to eq("payment_not_found")
      end
    end
  end

  describe "#call" do
    context "when the payment is for a product catalog invoice" do
      before do
        invoice.update!(invoice_type: :contract, status: :finalized)
        allow(lago_client).to receive(:post_with_response)
      end

      it "does not send it to the integration" do
        expect(service_call).to be_success
        expect(lago_client).not_to have_received(:post_with_response)
      end
    end

    context "with multi_connection when the invoice snapshotted a link other than the customer default" do
      let(:integration_customer) { create(:netsuite_customer, integration:, customer:, is_default: false) }
      let(:default_integration) { create(:xero_integration, organization:) }
      let(:response) { instance_double(Net::HTTPOK, body: File.read(Rails.root.join("spec/fixtures/integration_aggregator/payments/success_hash_response.json"))) }

      before do
        organization.enable_feature_flag!(:multi_connection)
        create(:xero_customer, integration: default_integration, customer:)
        create(:invoice_connection, invoice:, category: :accounting, payment_provider_customer: nil, integration_customer:)
        allow(lago_client).to receive(:post_with_response).and_return(response)
      end

      it "sends it with the connection of the snapshotted link" do
        expect(service_call).to be_success
        expect(lago_client).to have_received(:post_with_response).with({action_name:, input: params}, headers)
        expect(lago_client).not_to have_received(:post_with_response)
          .with(anything, hash_including("Connection-Id" => default_integration.connection_id))
      end
    end

    context "when the invoice skipped the accounting connection" do
      let(:response) { instance_double(Net::HTTPOK, body: File.read(Rails.root.join("spec/fixtures/integration_aggregator/payments/success_hash_response.json"))) }

      before do
        create(:invoice_connection, invoice:, category: :accounting, payment_provider_customer: nil, integration_customer: nil)
        allow(lago_client).to receive(:post_with_response).and_return(response)
      end

      it "sends it to the customer's accounting connection" do
        expect(service_call).to be_success
        expect(lago_client).to have_received(:post_with_response).with({action_name:, input: params}, headers)
      end

      context "with multi_connection" do
        before { organization.enable_feature_flag!(:multi_connection) }

        it "does not send it to the customer's accounting connection" do
          expect(service_call).to be_success
          expect(lago_client).not_to have_received(:post_with_response)
        end
      end
    end

    context "when integration_payment exists" do
      let(:integration_payment) do
        create(:integration_resource, integration:, syncable: payment, resource_type: "payment")
      end

      let(:response) { instance_double(Net::HTTPOK) }

      before do
        allow(lago_client).to receive(:post_with_response).with({action_name:, input: params}, headers).and_return(response)
        integration_payment
      end

      it "returns result without making an API call" do
        expect(lago_client).not_to have_received(:post_with_response)
        result = service_call

        expect(result).to be_success
        expect(result.external_id).to be_nil
      end
    end

    context "when service call is successful" do
      let(:response) { instance_double(Net::HTTPOK) }

      before do
        allow(lago_client).to receive(:post_with_response).with({action_name:, input: params}, headers).and_return(response)
        allow(response).to receive(:body).and_return(body)
      end

      context "when response is a string" do
        let(:body) do
          path = Rails.root.join("spec/fixtures/integration_aggregator/payments/success_string_response.json")
          File.read(path)
        end

        it "returns external id" do
          result = service_call

          expect(result).to be_success
          expect(result.external_id).to eq("999")
        end

        it "creates integration resource object" do
          expect { service_call }.to change(IntegrationResource, :count).by(1)

          integration_resource = IntegrationResource.order(created_at: :desc).first

          expect(integration_resource.syncable_id).to eq(payment.id)
          expect(integration_resource.syncable_type).to eq("Payment")
          expect(integration_resource.resource_type).to eq("payment")
        end

        it_behaves_like "throttles!", :netsuite, :xero, :quickbooks
      end

      context "when response is a hash" do
        context "when payment is succesfully created" do
          let(:body) do
            path = Rails.root.join("spec/fixtures/integration_aggregator/payments/success_hash_response.json")
            File.read(path)
          end

          it "returns external id" do
            result = service_call

            expect(result).to be_success
            expect(result.external_id).to eq("e68f6095-f8d2-4d7a-ac05-7bb919d0330e")
          end

          it "creates integration resource object" do
            expect { service_call }.to change(IntegrationResource, :count).by(1)

            integration_resource = IntegrationResource.order(created_at: :desc).first

            expect(integration_resource.syncable_id).to eq(payment.id)
            expect(integration_resource.syncable_type).to eq("Payment")
            expect(integration_resource.resource_type).to eq("payment")
          end

          it_behaves_like "throttles!", :netsuite, :xero, :quickbooks
        end

        context "when payment is not created" do
          let(:body) do
            path = Rails.root.join("spec/fixtures/integration_aggregator/payments/failure_hash_response.json")
            File.read(path)
          end

          it "does not return external id" do
            result = service_call

            expect(result).to be_success
            expect(result.external_id).to be(nil)
          end

          it "does not create integration resource object" do
            expect { service_call }.not_to change(IntegrationResource, :count)
          end

          it_behaves_like "throttles!", :netsuite, :xero, :quickbooks
        end
      end
    end

    context "when service call is not successful" do
      let(:body) do
        path = Rails.root.join("spec/fixtures/integration_aggregator/error_response.json")
        File.read(path)
      end

      let(:http_error) { LagoHttpClient::HttpError.new(error_code, body, nil) }

      before do
        allow(lago_client).to receive(:post_with_response).with({action_name:, input: params}, headers).and_raise(http_error)
      end

      context "when it is a server error" do
        let(:error_code) { 500 }

        it "returns an error" do
          expect do
            service_call
          end.to raise_error(http_error)
        end

        it "enqueues a SendWebhookJob" do
          expect { service_call }.to have_enqueued_job(SendWebhookJob).and raise_error(http_error)
        end
      end

      context "when it is a client error" do
        let(:error_code) { 400 }

        it "does not return an error" do
          expect { service_call }.not_to raise_error
        end

        it "returns result" do
          expect(service_call).to be_a(BaseResult)
        end

        it "enqueues a SendWebhookJob" do
          expect { service_call }.to have_enqueued_job(SendWebhookJob)
        end

        it_behaves_like "throttles!", :netsuite, :xero, :quickbooks
      end

      context "when it is a request limit error" do
        let(:error_code) { 429 }
        let(:body) { {error: {code: "SSS_REQUEST_LIMIT_EXCEEDED"}}.to_json }

        it "raises RequestLimitError" do
          expect { service_call }.to raise_error(Integrations::Aggregator::RequestLimitError)
        end
      end
    end

    context "with a payment on a payment request for a NetSuite customer" do
      let(:payment_request) { create(:payment_request, customer:, organization:) }
      let(:payment) { create(:payment, payable: payment_request) }

      before do
        create(:payment_request_applied_invoice, payment_request:, invoice:)
        allow(lago_client).to receive(:post_with_response)
      end

      it "sends nothing" do
        expect(service_call).to be_success
        expect(lago_client).not_to have_received(:post_with_response)
      end
    end

    context "when the NetSuite invoice is not synced yet" do
      let(:integration_invoice) { nil }

      it "raises so the job retries" do
        expect { service_call }.to raise_error(Integrations::Aggregator::BasePayload::Failure)
      end
    end

    context "with a QuickBooks integration" do
      let(:integration) { create(:quickbooks_integration, organization:) }
      let(:integration_customer) { create(:quickbooks_customer, integration:, customer:) }
      let(:quickbooks_input) do
        Integrations::Aggregator::Payments::Payloads::Quickbooks.new(integration:, payment:).body
      end

      let(:query_records) { [] }
      let(:query_response) { instance_double(Net::HTTPOK, body: {records: query_records}.to_json) }
      let(:auto_apply_credit) { false }

      before do
        allow(Integrations::Aggregator::FetchQuickbooksPreferencesService).to receive(:call).and_return(
          Integrations::Aggregator::FetchQuickbooksPreferencesService::Result.new.tap { |r| r.auto_apply_credit = auto_apply_credit }
        )
      end

      context "when QuickBooks applies open credits by itself" do
        let(:auto_apply_credit) { true }

        before { allow(lago_client).to receive(:post_with_response) }

        it "raises quickbooks_auto_apply_credit_on so the job retries it, and calls nothing" do
          expect { service_call }.to raise_error(Integrations::Aggregator::BasePayload::Failure) { |error| expect(error.code).to eq("quickbooks_auto_apply_credit_on") }
          expect(lago_client).not_to have_received(:post_with_response)
          expect(IntegrationResource.where(syncable: payment)).to be_empty
        end
      end

      context "when the QuickBooks preferences cannot be read" do
        let(:auto_apply_credit) { nil }

        before { allow(lago_client).to receive(:post_with_response) }

        it "raises quickbooks_preferences_lookup_failed so the job retries it, and calls nothing" do
          expect { service_call }.to raise_error(Integrations::Aggregator::BasePayload::Failure) { |error| expect(error.code).to eq("quickbooks_preferences_lookup_failed") }
          expect(lago_client).not_to have_received(:post_with_response)
        end
      end

      context "when QuickBooks creates the payment" do
        let(:response) do
          body = File.read(Rails.root.join("spec/fixtures/integration_aggregator/payments/quickbooks_create_payment_response.json"))
          instance_double(Net::HTTPOK, body:)
        end

        before do
          allow(lago_client).to receive(:post_with_response).and_return(response)
          allow(lago_client).to receive(:post_with_response)
            .with(hash_including(action_name: Integrations::Aggregator::BaseService::QUICKBOOKS_QUERY_ACTION), anything)
            .and_return(query_response)
        end

        it "sends the payment with the create-payment action and stores its QuickBooks id" do
          result = service_call

          expect(lago_client).to have_received(:post_with_response).with(
            hash_including(input: {query: "SELECT Id, PrivateNote FROM Payment WHERE CustomerRef = '#{integration_customer.external_customer_id}' " \
              "AND TxnDate = '#{payment.created_at.in_time_zone(customer.applicable_timezone).to_date.iso8601}'"}),
            anything
          )

          expect(lago_client).to have_received(:post_with_response)
            .with({action_name: "create-payment", input: quickbooks_input}, hash_including("Provider-Config-Key" => "quickbooks"))
          expect(result.external_id).to eq("2367")
          expect(IntegrationResource.find_by(syncable: payment, resource_type: "payment").external_id).to eq("2367")
        end
      end

      context "when QuickBooks answers without a payment id" do
        before do
          allow(lago_client).to receive(:post_with_response).and_return(instance_double(Net::HTTPOK, body: "{}"))
          allow(lago_client).to receive(:post_with_response)
            .with(hash_including(action_name: Integrations::Aggregator::BaseService::QUICKBOOKS_QUERY_ACTION), anything)
            .and_return(query_response)
        end

        it "sends the error webhook and links nothing" do
          expect { service_call }.to have_enqueued_job(SendWebhookJob)
            .with("customer.accounting_provider_error", customer, hash_including(provider_error: hash_including(error_code: "payment_id_missing")))
          expect(IntegrationResource.where(syncable: payment)).to be_empty
        end
      end

      context "when QuickBooks already holds the payment from a lost response" do
        let(:query_records) do
          [
            {"Id" => "11", "PrivateNote" => "Lago Payment: another-payment"},
            {"Id" => "12", "PrivateNote" => "Lago Payment: #{payment.id}"}
          ]
        end

        before do
          allow(lago_client).to receive(:post_with_response)
            .with(hash_including(action_name: Integrations::Aggregator::BaseService::QUICKBOOKS_QUERY_ACTION), anything)
            .and_return(query_response)
        end

        it "links it and creates nothing" do
          result = service_call

          expect(result.external_id).to eq("12")
          expect(IntegrationResource.find_by(syncable: payment, resource_type: "payment").external_id).to eq("12")
          expect(lago_client).not_to have_received(:post_with_response).with(hash_including(action_name: "create-payment"), anything)
        end
      end

      context "when the lookup returns no records" do
        before do
          allow(lago_client).to receive(:post_with_response)
            .with(hash_including(action_name: Integrations::Aggregator::BaseService::QUICKBOOKS_QUERY_ACTION), anything)
            .and_return(instance_double(Net::HTTPOK, body: "{}"))
        end

        it "raises so the job retries the lookup, and creates nothing" do
          expect { service_call }.to raise_error(Integrations::Aggregator::BasePayload::Failure) { |e| expect(e.code).to eq("payment_lookup_failed") }
          expect(lago_client).not_to have_received(:post_with_response).with(hash_including(action_name: "create-payment"), anything)
        end
      end

      context "when the invoice is not in QuickBooks yet" do
        let(:integration_invoice) { nil }

        it "stops without calling QuickBooks, an error webhook or a retry" do
          allow(lago_client).to receive(:post_with_response)

          expect(service_call).to be_success
          expect(lago_client).not_to have_received(:post_with_response)
          expect(SendWebhookJob).not_to have_been_enqueued
        end
      end

      context "when QuickBooks rate limits the call" do
        before do
          allow(lago_client).to receive(:post_with_response)
            .and_raise(LagoHttpClient::HttpError.new(429, {fault: {type: "ThrottlingFault"}}.to_json, nil))
        end

        it "retries at the next window, without an error webhook or a link" do
          expect { service_call }.to raise_error(BaseService::NextWindowThrottlingError)
          expect(SendWebhookJob).not_to have_been_enqueued
          expect(IntegrationResource.where(syncable: payment)).to be_empty
        end
      end

      context "with a payment on a payment request" do
        let(:payment_request) { create(:payment_request, customer:, organization:, amount_cents: 1_000) }
        let(:payment) { create(:payment, payable: payment_request, amount_cents: 1_000, amount_currency: "EUR") }
        let(:first_invoice) { create(:invoice, customer:, organization:, status: :finalized, total_amount_cents: 400) }
        let(:second_invoice) { create(:invoice, customer:, organization:, status: :finalized, total_amount_cents: 600) }
        let(:response) do
          body = File.read(Rails.root.join("spec/fixtures/integration_aggregator/payments/quickbooks_create_payment_response.json"))
          instance_double(Net::HTTPOK, body:)
        end

        before do
          [first_invoice, second_invoice].each do |paid_invoice|
            create(:payment_request_applied_invoice, payment_request:, invoice: paid_invoice)
            create(:integration_resource, syncable: paid_invoice, integration:, external_id: "qb-#{paid_invoice.total_amount_cents}")
          end
          allow(lago_client).to receive(:post_with_response).and_return(response)
          allow(lago_client).to receive(:post_with_response)
            .with(hash_including(action_name: Integrations::Aggregator::BaseService::QUICKBOOKS_QUERY_ACTION), anything)
            .and_return(query_response)
        end

        it "sends one payment with a line per invoice and stores its QuickBooks id" do
          service_call

          expect(lago_client).to have_received(:post_with_response).with(
            hash_including(action_name: "create-payment", input: hash_including("Line" => [
              {"Amount" => 4, "LinkedTxn" => [{"TxnId" => "qb-400", "TxnType" => "Invoice"}]},
              {"Amount" => 6, "LinkedTxn" => [{"TxnId" => "qb-600", "TxnType" => "Invoice"}]}
            ])),
            anything
          ).once
          expect(IntegrationResource.find_by(syncable: payment, resource_type: "payment").external_id).to eq("2367")
        end

        context "when an invoice of the request is not synced yet" do
          before { IntegrationResource.find_by(syncable: second_invoice).destroy! }

          it "stops without calling QuickBooks: the sync of that invoice sends the payment" do
            expect(service_call).to be_success
            expect(lago_client).not_to have_received(:post_with_response)
          end
        end

        context "when an invoice of the request is a draft" do
          let(:second_invoice) { create(:invoice, customer:, organization:, status: :draft, total_amount_cents: 600) }

          it "sends nothing" do
            expect(service_call).to be_success
            expect(lago_client).not_to have_received(:post_with_response)
          end
        end
      end

      context "when a payment request's payment is below what its invoices still owe" do
        let(:payment_request) { create(:payment_request, customer:, organization:, amount_cents: 1_000) }
        let(:payment) { create(:payment, payable: payment_request, amount_cents: 1_000) }
        let(:invoice) { create(:invoice, customer:, organization:, status: :finalized, total_amount_cents: 1_400) }

        before do
          create(:payment_request_applied_invoice, payment_request:, invoice:)
          allow(lago_client).to receive(:post_with_response)
        end

        it "sends the error webhook and books nothing" do
          expect { service_call }.to have_enqueued_job(SendWebhookJob)
            .with("customer.accounting_provider_error", customer, hash_including(provider_error: hash_including(error_code: "payment_split_mismatch")))
          expect(lago_client).not_to have_received(:post_with_response)
        end
      end
    end
  end

  describe "Nango action" do
    let(:response) { instance_double(Net::HTTPOK, body: '"1"') }

    before { allow(lago_client).to receive(:post_with_response).and_return(response) }

    context "with a Xero integration" do
      let(:integration) { create(:xero_integration, organization:) }
      let(:integration_customer) { create(:xero_customer, integration:, customer:) }

      it "triggers the xero-create-payment action" do
        service_call

        expect(lago_client).to have_received(:post_with_response)
          .with(hash_including(action_name: "xero-create-payment"), anything)
      end
    end
  end
end
