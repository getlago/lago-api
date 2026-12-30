# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::Invoices::CreateService do
  subject(:service_call) { described_class.call(invoice:) }

  let(:service) { described_class.new(invoice:) }
  let(:lago_client) { instance_double(LagoHttpClient::Client) }
  let(:endpoint) { "https://api.nango.dev/action/trigger" }
  let(:action_name) { "netsuite-create-invoice" }
  let(:charge) { create(:standard_charge, billable_metric:) }
  let(:current_time) { Time.current }
  let(:integration_collection_mapping1) do
    create(
      :netsuite_collection_mapping,
      integration:,
      mapping_type: :fallback_item,
      settings: {external_id: "1", external_account_code: "11", external_name: ""}
    )
  end
  let(:integration_collection_mapping2) do
    create(
      :netsuite_collection_mapping,
      integration:,
      mapping_type: :coupon,
      settings: {external_id: "2", external_account_code: "22", external_name: ""}
    )
  end
  let(:integration_collection_mapping3) do
    create(
      :netsuite_collection_mapping,
      integration:,
      mapping_type: :subscription_fee,
      settings: {external_id: "3", external_account_code: "33", external_name: ""}
    )
  end
  let(:integration_collection_mapping4) do
    create(
      :netsuite_collection_mapping,
      integration:,
      mapping_type: :minimum_commitment,
      settings: {external_id: "4", external_account_code: "44", external_name: ""}
    )
  end
  let(:integration_collection_mapping5) do
    create(
      :netsuite_collection_mapping,
      integration:,
      mapping_type: :tax,
      settings: {external_id: "5", external_account_code: "55", external_name: ""}
    )
  end
  let(:integration_collection_mapping6) do
    create(
      :netsuite_collection_mapping,
      integration:,
      mapping_type: :prepaid_credit,
      settings: {external_id: "6", external_account_code: "66", external_name: ""}
    )
  end
  let(:integration_mapping_add_on) do
    create(
      :netsuite_mapping,
      integration:,
      mappable_type: "AddOn",
      mappable_id: add_on.id,
      settings: {external_id: "m1", external_account_code: "m11", external_name: ""}
    )
  end
  let(:integration_mapping_bm) do
    create(
      :netsuite_mapping,
      integration:,
      mappable_type: "BillableMetric",
      mappable_id: billable_metric.id,
      settings: {external_id: "m2", external_account_code: "m22", external_name: ""}
    )
  end
  let(:invoice) do
    create(
      :invoice,
      customer:,
      organization:,
      coupons_amount_cents: 2000,
      prepaid_credit_amount_cents: 4000,
      credit_notes_amount_cents: 6000,
      taxes_amount_cents: 8000
    )
  end
  let(:fee_sub) do
    create(
      :fee,
      invoice:,
      created_at: current_time - 3.seconds
    )
  end
  let(:minimum_commitment_fee) do
    create(
      :minimum_commitment_fee,
      invoice:,
      created_at: current_time - 2.seconds
    )
  end
  let(:charge_fee) do
    create(
      :charge_fee,
      invoice:,
      charge:,
      units: 2,
      precise_unit_amount: 4.12121212123337777,
      created_at: current_time
    )
  end
  let(:headers) do
    {
      "Connection-Id" => integration.connection_id,
      "Authorization" => "Bearer #{ENV["NANGO_SECRET_KEY"]}",
      "Provider-Config-Key" => "netsuite-tba"
    }
  end
  let(:invoice_url) do
    url = Rails.application.config.lago_front_url

    URI.join(url, "/#{invoice.customer.organization.slug}/customer/#{invoice.customer.id}/", "invoice/#{invoice.id}/overview").to_s
  end
  let(:due_date) { invoice.payment_due_date.strftime("%-m/%-d/%Y") }
  let(:issuing_date) { invoice.issuing_date.strftime("%-m/%-d/%Y") }
  let(:params) do
    {
      "type" => "invoice",
      "isDynamic" => true,
      "columns" => {
        "tranid" => invoice.number,
        "taxregoverride" => true,
        "taxdetailsoverride" => true,
        "entity" => integration_customer.external_customer_id,
        "custbody_lago_id" => invoice.id,
        "custbody_ava_disable_tax_calculation" => true,
        "custbody_lago_invoice_link" => invoice_url,
        "trandate" => anything,
        "duedate" => due_date,
        "lago_plan_codes" => invoice.invoice_subscriptions.map(&:subscription).map(&:plan).map(&:code).join(",")
      },
      "lines" => [
        {
          "sublistId" => "item",
          "lineItems" => [
            {
              "item" => "3",
              "account" => "33",
              "quantity" => 0.0,
              "rate" => 0.0,
              "amount" => 2.0,
              "taxdetailsreference" => anything,
              "custcol_service_period_date_from" => anything,
              "custcol_service_period_date_to" => anything,
              "description" => anything,
              "item_source" => anything
            },
            {
              "item" => "4",
              "account" => "44",
              "quantity" => 0.0,
              "rate" => 0.0,
              "amount" => 2.0,
              "taxdetailsreference" => anything,
              "custcol_service_period_date_from" => anything,
              "custcol_service_period_date_to" => anything,
              "description" => anything,
              "item_source" => anything
            },
            {
              "item" => "m2",
              "account" => "m22",
              "quantity" => 2,
              "rate" => 4.1212121212334,
              "amount" => 2.0,
              "taxdetailsreference" => anything,
              "custcol_service_period_date_from" => anything,
              "custcol_service_period_date_to" => anything,
              "description" => anything,
              "item_source" => anything
            },
            {
              "item" => "2",
              "account" => "22",
              "quantity" => 1,
              "rate" => -20.0,
              "taxdetailsreference" => "coupon_item",
              "description" => anything,
              "item_source" => anything
            },
            {
              "item" => "6",
              "account" => "66",
              "quantity" => 1,
              "rate" => -40.0,
              "taxdetailsreference" => "credit_item",
              "description" => anything,
              "item_source" => anything
            },
            {
              "item" => "1", # Fallback item instead of credit note
              "account" => "11",
              "quantity" => 1,
              "rate" => -60.0,
              "taxdetailsreference" => "credit_note_item",
              "description" => anything,
              "item_source" => anything
            }
          ]
        }
      ],
      "options" => {
        "ignoreMandatoryFields" => false,
        "fullInvoicePayload" => {
          "invoice_payload" => hash_including(
            lago_id: invoice.id,
            billing_entity_code: anything,
            sequential_id: invoice.sequential_id,
            number: invoice.number,
            issuing_date: invoice.issuing_date&.iso8601,
            payment_due_date: invoice.payment_due_date&.iso8601,
            net_payment_term: invoice.net_payment_term,
            invoice_type: invoice.invoice_type,
            status: invoice.status,
            payment_status: invoice.payment_status,
            currency: invoice.currency,
            fees_amount_cents: invoice.fees_amount_cents,
            taxes_amount_cents: invoice.taxes_amount_cents,
            coupons_amount_cents: invoice.coupons_amount_cents,
            credit_notes_amount_cents: invoice.credit_notes_amount_cents,
            prepaid_credit_amount_cents: invoice.prepaid_credit_amount_cents,
            total_amount_cents: invoice.total_amount_cents,
            total_due_amount_cents: invoice.total_due_amount_cents,
            version_number: invoice.version_number,
            self_billed: invoice.self_billed,
            customer: hash_including(
              lago_id: customer.id,
              external_id: customer.external_id,
              name: customer.name,
              integration_customers: anything
            ),
            fees: invoice.fees.map do |fee|
              hash_including(
                lago_id: fee.id,
                lago_invoice_id: fee.invoice_id,
                lago_subscription_id: fee.subscription_id,
                lago_customer_id: fee.customer&.id,
                amount_cents: fee.amount_cents,
                amount_currency: fee.amount_currency,
                taxes_amount_cents: fee.taxes_amount_cents,
                total_amount_cents: fee.total_amount_cents,
                units: fee.units,
                precise_unit_amount: fee.precise_unit_amount,
                item: hash_including(
                  type: fee.fee_type,
                  code: fee.item_code,
                  name: fee.item_name
                )
              )
            end,
            credits: anything,
            metadata: anything,
            applied_taxes: anything,
            billing_periods: anything
          )
        }
      }
    }
  end
  let(:integration) { create(:netsuite_integration, organization:) }
  let(:integration_customer) { create(:netsuite_customer, integration:, customer:) }

  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:customer) { create_default(:customer, organization:) }

  before_all do
    create_default(:plan)
    create_default(:billing_entity)
  end

  let_it_be(:add_on) { create(:add_on, organization:) }
  let_it_be(:billable_metric) { create(:billable_metric, organization:) }

  before do
    allow(LagoHttpClient::Client).to receive(:new)
      .with(endpoint, retries_on: [OpenSSL::SSL::SSLError])
      .and_return(lago_client)

    integration_customer
    charge
    integration_collection_mapping1
    integration_collection_mapping2
    integration_collection_mapping3
    integration_collection_mapping4
    integration_collection_mapping5
    integration_collection_mapping6
    integration_mapping_add_on
    integration_mapping_bm
    fee_sub
    minimum_commitment_fee
    charge_fee

    integration.sync_invoices = true
    integration.save!
  end

  describe "#call_async" do
    subject(:service_call_async) { described_class.new(invoice:).call_async }

    context "when invoice exists" do
      it "enqueues invoice create job with find_first: false by default" do
        expect { service_call_async }
          .to enqueue_job(Integrations::Aggregator::Invoices::CreateJob)
          .with(invoice:, find_first: false)
      end

      context "when find_first: true is passed" do
        subject(:service_call_async) { described_class.new(invoice:, find_first: true).call_async }

        it "forwards find_first: true to the job" do
          expect { service_call_async }
            .to enqueue_job(Integrations::Aggregator::Invoices::CreateJob)
            .with(invoice:, find_first: true)
        end
      end

      [
        [:quickbooks_integration, :quickbooks_customer],
        [:xero_integration, :xero_customer]
      ].each do |integration_factory, customer_factory|
        context "with a #{customer_factory}" do
          let(:integration) { create(integration_factory, organization:) }
          let(:integration_customer) { create(customer_factory, integration:, customer:) }

          it "enqueues the job without find_first" do
            expect { service_call_async }
              .to enqueue_job(Integrations::Aggregator::Invoices::CreateJob)
              .with(invoice:)
          end

          context "when find_first: true is passed" do
            subject(:service_call_async) { described_class.new(invoice:, find_first: true).call_async }

            it "enqueues the job without find_first" do
              expect { service_call_async }
                .to enqueue_job(Integrations::Aggregator::Invoices::CreateJob)
                .with(invoice:)
            end
          end
        end
      end

      context "when the customer has no accounting integration" do
        subject(:service_call_async) { described_class.new(invoice:, find_first: true).call_async }

        let(:integration_customer) { nil }

        it "enqueues the job without find_first" do
          expect { service_call_async }
            .to enqueue_job(Integrations::Aggregator::Invoices::CreateJob)
            .with(invoice:)
        end
      end
    end

    context "when invoice does not exist" do
      let(:invoice) { nil }

      it "returns an error" do
        result = service_call_async

        expect(result).not_to be_success
        expect(result.error.error_code).to eq("invoice_not_found")
      end
    end
  end

  describe "#call" do
    context "when the invoice is a product catalog invoice" do
      before do
        invoice.update!(invoice_type: :contract, status: :finalized)
        allow(lago_client).to receive(:post_with_response)
      end

      it "does not send it to the integration" do
        result = service_call

        expect(result).to be_success
        expect(lago_client).not_to have_received(:post_with_response)
      end
    end

    context "with multi_connection when the invoice snapshotted a link other than the customer default" do
      let(:integration_customer) { create(:netsuite_customer, integration:, customer:, is_default: false) }
      let(:default_integration) { create(:xero_integration, organization:) }
      let(:response) { instance_double(Net::HTTPOK, body: File.read(Rails.root.join("spec/fixtures/integration_aggregator/invoices/success_hash_response.json"))) }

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
      let(:response) { instance_double(Net::HTTPOK, body: File.read(Rails.root.join("spec/fixtures/integration_aggregator/invoices/success_hash_response.json"))) }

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

    context "when integration_invoice exists" do
      let(:integration_invoice) { create(:integration_resource, integration:, syncable: invoice) }
      let(:response) { instance_double(Net::HTTPOK) }

      before do
        allow(lago_client).to receive(:post_with_response).with({action_name:, input: params}, headers).and_return(response)
        integration_invoice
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

      context "when response is a hash" do
        context "when invoice is succesfully created" do
          let(:body) do
            path = Rails.root.join("spec/fixtures/integration_aggregator/invoices/success_hash_response.json")
            File.read(path)
          end

          it "returns external id" do
            result = service_call

            expect(result).to be_success
            expect(result.external_id).to eq("cc1576cf-7b1c-480e-8f25-ae10fa34d6d1")
          end

          it "creates integration resource object" do
            expect { service_call }.to change(IntegrationResource, :count).by(1)

            integration_resource = IntegrationResource.order(created_at: :desc).first

            expect(integration_resource.syncable_id).to eq(invoice.id)
            expect(integration_resource.syncable_type).to eq("Invoice")
            expect(integration_resource.resource_type).to eq("invoice")
          end

          it_behaves_like "throttles!", :anrok, :netsuite, :xero
        end

        context "when invoice is not created" do
          let(:body) do
            path = Rails.root.join("spec/fixtures/integration_aggregator/invoices/failure_hash_response.json")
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

          it_behaves_like "throttles!", :anrok, :netsuite, :xero
        end
      end

      context "when response is a string" do
        let(:body) do
          path = Rails.root.join("spec/fixtures/integration_aggregator/invoices/success_string_response.json")
          File.read(path)
        end

        it "returns external id" do
          result = service_call

          expect(result).to be_success
          expect(result.external_id).to eq("456")
        end

        it "creates integration resource object" do
          expect { service_call }
            .to change(IntegrationResource, :count).by(1)

          integration_resource = IntegrationResource.order(created_at: :desc).first

          expect(integration_resource.syncable_id).to eq(invoice.id)
          expect(integration_resource.syncable_type).to eq("Invoice")
          expect(integration_resource.resource_type).to eq("invoice")
        end

        it_behaves_like "throttles!", :anrok, :netsuite, :xero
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

        it "does not raise an error" do
          expect { service_call }.not_to raise_error
        end

        it "returns a failure result" do
          result = service_call
          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::NonRetryableFailure)
        end

        it "enqueues a SendWebhookJob" do
          expect { service_call }.to have_enqueued_job(SendWebhookJob)
        end
      end

      context "when it is a request limit error" do
        let(:error_code) { 429 }
        let(:body) { {error: {code: "SSS_REQUEST_LIMIT_EXCEEDED"}}.to_json }

        it "raises RequestLimitError" do
          expect { service_call }.to raise_error(Integrations::Aggregator::RequestLimitError)
        end
      end
    end

    context "when there is payload error" do
      let(:integration) { create(:xero_integration, organization:) }
      let(:integration_customer) { create(:xero_customer, integration:, customer:) }
      let(:lago_client) { instance_double(LagoHttpClient::Client) }
      let(:action_name) { "xero-create-invoice" }
      let(:integration_collection_mapping1) { nil }
      let(:integration_collection_mapping2) { nil }
      let(:integration_collection_mapping3) { nil }
      let(:integration_collection_mapping4) { nil }
      let(:integration_collection_mapping5) { nil }
      let(:integration_collection_mapping6) { nil }
      let(:integration_mapping_add_on) { nil }
      let(:integration_mapping_bm) { nil }
      let(:response) { instance_double(Net::HTTPOK) }
      let(:headers) do
        {
          "Connection-Id" => integration.connection_id,
          "Authorization" => "Bearer #{ENV["NANGO_SECRET_KEY"]}",
          "Provider-Config-Key" => "xero"
        }
      end
      let(:body) do
        path = Rails.root.join("spec/fixtures/integration_aggregator/invoices/success_hash_response.json")
        File.read(path)
      end

      before do
        allow(lago_client).to receive(:post_with_response).with({action_name:, input: params}, headers).and_return(response)
        allow(response).to receive(:body).and_return(body)
      end

      it "sends error webhook" do
        expect { service_call }.to have_enqueued_job(SendWebhookJob)
      end

      it "returns a failure result" do
        result = service_call
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NonRetryableFailure)
      end

      it_behaves_like "throttles!", :anrok, :netsuite, :xero
    end

    context "with a Xero failed invoice carrying a code" do
      let(:integration) { create(:xero_integration, organization:) }
      let(:integration_customer) { create(:xero_customer, integration:, customer:) }
      let(:integration_collection_mapping1) do
        create(:xero_collection_mapping, integration:, mapping_type: :fallback_item, settings: {external_id: "1", external_account_code: "11", external_name: ""})
      end
      let(:integration_collection_mapping2) { nil }
      let(:integration_collection_mapping3) { nil }
      let(:integration_collection_mapping4) { nil }
      let(:integration_collection_mapping5) { nil }
      let(:integration_collection_mapping6) { nil }
      let(:integration_mapping_add_on) { nil }
      let(:integration_mapping_bm) { nil }
      let(:response) { instance_double(Net::HTTPOK) }
      let(:body) do
        {
          "succeededInvoices" => [],
          "failedInvoices" => [{"code" => "currency_mismatch", "validation_errors" => [{"Message" => "Currency differs"}]}]
        }.to_json
      end

      before do
        allow(lago_client).to receive(:post_with_response).and_return(response)
        allow(response).to receive(:body).and_return(body)
      end

      it "keeps the validation error path" do
        result = nil

        expect { result = service_call }.to have_enqueued_job(SendWebhookJob).with(
          "customer.accounting_provider_error",
          customer,
          provider: "xero",
          provider_code: integration.code,
          provider_error: {message: "Currency differs", error_code: "Validation error"}
        ).exactly(:once)
        expect(result).to be_success
        expect(lago_client).to have_received(:post_with_response).with(hash_including(action_name: "xero-create-invoice"), anything)
      end
    end

    context "with a QuickBooks customer" do
      let(:integration) { create(:quickbooks_integration, organization:) }
      let(:integration_customer) { create(:quickbooks_customer, integration:, customer:) }
      let(:headers) do
        {
          "Connection-Id" => "quickbooks-test-connection",
          "Authorization" => "Bearer #{ENV["NANGO_SECRET_KEY"]}",
          "Provider-Config-Key" => "quickbooks"
        }
      end
      let(:payload) { Integrations::Aggregator::Invoices::Payloads::Factory.new_instance(integration_customer:, invoice:) }
      let(:integration_collection_mapping1) do
        tax_code
        create(:quickbooks_collection_mapping, integration:, mapping_type: :tax, settings: {external_id: "TAX-0"})
      end
      let(:integration_collection_mapping2) do
        create(:quickbooks_collection_mapping, integration:, mapping_type: :subscription_fee, settings: {external_id: "QB-SUB"})
      end
      let(:integration_collection_mapping3) { nil }
      let(:integration_collection_mapping4) { nil }
      let(:integration_collection_mapping5) { nil }
      let(:integration_collection_mapping6) { nil }
      let(:integration_mapping_add_on) { nil }
      let(:integration_mapping_bm) { nil }
      let(:tax_code) { create(:integration_item, integration:, item_type: :tax, tax_rate: 0, external_id: "TAX-0") }
      let(:currency) { "USD" }
      let(:number) { "LAGO-202611-0001" }
      let(:total_amount_cents) { 10_000 }
      let(:invoice) do
        create(
          :invoice,
          customer:,
          organization:,
          currency:,
          number:,
          fees_amount_cents: 10_000,
          taxes_amount_cents: 0,
          total_amount_cents:
        )
      end
      let(:fee_sub) do
        create(:fee, invoice:, units: 1, amount_cents: 10_000, precise_unit_amount: 100, amount_currency: currency, taxes_amount_cents: 0)
      end
      let(:minimum_commitment_fee) { nil }
      let(:charge_fee) { nil }
      let(:limiter) { instance_double(Throttling::Base) }

      let(:query) { "SELECT Id, PrivateNote FROM Invoice WHERE DocNumber = 'LAGO-202611-0001'" }
      let(:query_request) { {action_name: "query-entities", input: {query:}} }
      let(:create_request) { {action_name: "quickbooks-create-invoice", input: payload.body} }
      let(:records) { [] }
      let(:auto_apply_credit) { false }

      before do
        allow(Throttling).to receive(:for).and_call_original
        allow(Throttling).to receive(:for).with(:quickbooks).and_return(limiter)
        allow(Integrations::Aggregator::FetchQuickbooksPreferencesService).to receive(:call).and_return(
          Integrations::Aggregator::FetchQuickbooksPreferencesService::Result.new.tap { |r| r.auto_apply_credit = auto_apply_credit }
        )
        allow(limiter).to receive(:check).and_return(true)

        allow(lago_client).to receive(:post_with_response)
          .with(hash_including(action_name: "query-entities"), headers).and_return(nango_response({records:}.to_json))
        allow(lago_client).to receive(:post_with_response)
          .with(hash_including(action_name: "quickbooks-create-invoice"), headers)
          .and_return(nango_response(fixture("quickbooks_create_invoice_response.json")))
      end

      def fixture(name)
        File.read(Rails.root.join("spec/fixtures/integration_aggregator/invoices", name))
      end

      def nango_response(body)
        instance_double(Net::HTTPOK, body:)
      end

      def expect_error_webhook(code, message)
        expect(SendWebhookJob).to have_been_enqueued.with(
          "customer.accounting_provider_error",
          customer,
          provider: "quickbooks",
          provider_code: integration.code,
          provider_error: {message:, error_code: code}
        ).exactly(:once)
      end

      def expect_non_retryable_failure(result, code, message)
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NonRetryableFailure)
        expect(result.error.code).to eq(code)
        expect(result.error.error_message).to eq(message)
        expect_error_webhook(code, message)
        expect(IntegrationResource.where(syncable_id: invoice.id)).to be_empty
      end

      context "when no QuickBooks invoice holds the number" do
        it "looks it up, creates it with its tax in one call, then records the link" do
          result = nil

          expect { result = service_call }.to change(IntegrationResource, :count).by(1)

          expect(lago_client).to have_received(:post_with_response).with(query_request, headers).ordered
          expect(lago_client).to have_received(:post_with_response).with(create_request, headers).ordered
          expect(lago_client).to have_received(:post_with_response).twice
          expect(result).to be_success
          expect(result.external_id).to eq("145")

          resource = IntegrationResource.order(created_at: :desc).first
          expect(resource).to have_attributes(
            integration_id: integration.id,
            external_id: "145",
            syncable_id: invoice.id,
            syncable_type: "Invoice",
            resource_type: "invoice"
          )
        end

        it "enqueues no void" do
          expect { service_call }.not_to have_enqueued_job(Integrations::Aggregator::Invoices::VoidJob)
        end

        context "when the invoice is voided while QuickBooks creates it" do
          before do
            allow(lago_client).to receive(:post_with_response).with(create_request, headers) do
              Invoice.where(id: invoice.id).update_all(status: Invoice.statuses[:voided]) # rubocop:disable Rails/SkipsModelValidations
              nango_response(fixture("quickbooks_create_invoice_response.json"))
            end
          end

          it "records the link, then voids it in QuickBooks" do
            expect { service_call }.to have_enqueued_job(Integrations::Aggregator::Invoices::VoidJob).with(invoice:)
            expect(IntegrationResource.find_by(syncable_id: invoice.id).external_id).to eq("145")
          end
        end

        context "with a payment that succeeded before the invoice was synced" do
          let(:payment) { manual_payment(:succeeded) }
          let(:synced_payment) { manual_payment(:succeeded) }
          let(:failed_payment) { manual_payment(:failed) }

          before do
            integration.update!(sync_payments: true)
            create(:integration_resource, integration:, syncable: synced_payment, resource_type: :payment)
            failed_payment
          end

          def manual_payment(status)
            create(:payment, payable: invoice, payment_type: :manual, payment_provider: nil, payment_provider_customer: nil, reference: "Wire", payable_payment_status: status)
          end

          it "sends the payment once the invoice is linked" do
            expect(Integrations::Aggregator::Payments::CreateService.call(payment:)).to be_success
            expect(lago_client).not_to have_received(:post_with_response)

            expect { service_call }.to have_enqueued_job(Integrations::Aggregator::Payments::CreateJob).with(payment:).exactly(:once)
            expect(Integrations::Aggregator::Payments::CreateJob).not_to have_been_enqueued.with(payment: synced_payment)
            expect(Integrations::Aggregator::Payments::CreateJob).not_to have_been_enqueued.with(payment: failed_payment)
          end

          context "with a payment request paying this invoice and another one" do
            let(:payment_request) { create(:payment_request, customer:, organization:) }
            let(:other_invoice) { create(:invoice, customer:, organization:) }
            let(:request_payment) do
              create(:payment, payable: payment_request, payment_provider: nil, payment_provider_customer: nil, payable_payment_status: :succeeded)
            end

            before do
              [invoice, other_invoice].each { |paid_invoice| create(:payment_request_applied_invoice, payment_request:, invoice: paid_invoice) }
              request_payment
            end

            it "queues the payment, which waits for the sync of the other invoice" do
              expect { service_call }.to have_enqueued_job(Integrations::Aggregator::Payments::CreateJob).with(payment: request_payment)
              expect(Integrations::Aggregator::Payments::CreateService.call(payment: request_payment)).to be_success
              expect(lago_client).not_to have_received(:post_with_response).with(hash_including(action_name: "create-payment"), anything)
            end
          end

          context "when payments are not synced" do
            before { integration.update!(sync_payments: false) }

            it "queues nothing" do
              expect { service_call }.not_to have_enqueued_job(Integrations::Aggregator::Payments::CreateJob)
            end
          end
        end

        context "with the body sent to Nango" do
          let(:sent_inputs) { [] }

          before do
            allow(lago_client).to receive(:post_with_response)
              .with(hash_including(action_name: "quickbooks-create-invoice"), headers) do |request, _headers|
                sent_inputs << request[:input]
                nango_response(fixture("quickbooks_create_invoice_response.json"))
              end
          end

          it "sends the lines with their tax code, the invoice tax and the marker, with numbers" do
            service_call

            expect(sent_inputs.size).to eq(1)
            expect(JSON.parse(sent_inputs.first.to_json)).to eq(
              "customerRef" => {"value" => integration_customer.external_customer_id},
              "txnDate" => invoice.issuing_date.iso8601,
              "dueDate" => invoice.payment_due_date.iso8601,
              "docNumber" => "LAGO-202611-0001",
              "customerMemo" => {"value" => "Invoice LAGO-202611-0001"},
              "currencyRef" => {"value" => "USD"},
              "privateNote" => "Lago Invoice: #{invoice.id}",
              "requestId" => invoice.id,
              "line" => [
                {
                  "detailType" => "SalesItemLineDetail",
                  "amount" => 100,
                  "description" => "Subscription",
                  "salesItemLineDetail" => {
                    "itemRef" => {"value" => "QB-SUB"},
                    "qty" => 1,
                    "unitPrice" => 100,
                    "taxCodeRef" => {"value" => "TAX"}
                  }
                }
              ],
              "txnTaxDetail" => {"txnTaxCodeRef" => {"value" => "TAX-0"}, "totalTax" => 0}
            )
          end
        end

        it "sends the Lago invoice id as requestId in the create input only" do
          service_call

          expect(lago_client).to have_received(:post_with_response)
            .with(hash_including(action_name: "quickbooks-create-invoice", input: hash_including("requestId" => invoice.id)), headers)
            .once
          expect(lago_client).to have_received(:post_with_response)
            .with({action_name: "query-entities", input: hash_excluding("requestId")}, headers)
            .once
          expect(lago_client).to have_received(:post_with_response).with(query_request, headers).once
        end

        it "throttles each of the two QuickBooks calls" do
          service_call

          expect(limiter).to have_received(:check).twice
        end

        context "when quickbooks-create-invoice returns no id" do
          before do
            allow(lago_client).to receive(:post_with_response)
              .with(create_request, headers).and_return(nango_response({}.to_json))
          end

          it "fails without a link" do
            result = service_call

            expect_non_retryable_failure(result, "invoice_id_missing", "QuickBooks returned no invoice id")
          end
        end

        context "when the response is not an object" do
          before do
            allow(lago_client).to receive(:post_with_response)
              .with(create_request, headers).and_return(nango_response("null"))
          end

          it "fails without a link" do
            result = service_call

            expect_non_retryable_failure(result, "invoice_id_missing", "QuickBooks returned no invoice id")
          end
        end

        context "when the id is a number" do
          before do
            allow(lago_client).to receive(:post_with_response)
              .with(create_request, headers).and_return(nango_response({id: 145}.to_json))
          end

          it "records the id as a string" do
            result = service_call

            expect(result).to be_success
            expect(result.external_id).to eq("145")
            expect(IntegrationResource.find_by(syncable_id: invoice.id).external_id).to eq("145")
          end
        end
      end

      context "when QuickBooks applies open credits by itself" do
        let(:auto_apply_credit) { true }

        it "fails with quickbooks_auto_apply_credit_on and calls nothing" do
          result = service_call

          expect_non_retryable_failure(result, "quickbooks_auto_apply_credit_on", "Quickbooks auto apply credit on")
          expect(lago_client).not_to have_received(:post_with_response)
        end
      end

      context "when the QuickBooks preferences cannot be read" do
        let(:auto_apply_credit) { nil }

        it "fails with quickbooks_preferences_lookup_failed and calls nothing" do
          result = service_call

          expect_non_retryable_failure(result, "quickbooks_preferences_lookup_failed", "Quickbooks preferences lookup failed")
          expect(lago_client).not_to have_received(:post_with_response)
        end
      end

      context "when the Lago invoice was voided before a create retry" do
        before { invoice.update!(status: :voided) }

        context "when an earlier attempt created the QuickBooks invoice" do
          let(:records) { [{"Id" => "145", "PrivateNote" => "Lago Invoice: #{invoice.id}"}] }

          it "records the link and voids it, without creating one" do
            expect { service_call }.to change(IntegrationResource, :count).by(1)
              .and have_enqueued_job(Integrations::Aggregator::Invoices::VoidJob).with(invoice:)

            expect(IntegrationResource.find_by(syncable_id: invoice.id).external_id).to eq("145")
            expect(lago_client).to have_received(:post_with_response).with(query_request, headers).once
            expect(lago_client).to have_received(:post_with_response).once
          end
        end

        context "when no QuickBooks invoice holds the number" do
          it "creates nothing" do
            expect { service_call }.not_to change(IntegrationResource, :count)

            expect(lago_client).to have_received(:post_with_response).with(query_request, headers).once
            expect(lago_client).to have_received(:post_with_response).once
            expect(Integrations::Aggregator::Invoices::VoidJob).not_to have_been_enqueued
          end
        end
      end

      context "when the QuickBooks invoice of this Lago invoice exists" do
        let(:records) { [{"Id" => "145", "PrivateNote" => "Lago Invoice: #{invoice.id}"}] }

        it "records the link without sending anything" do
          result = nil

          expect { result = service_call }.to change(IntegrationResource, :count).by(1)

          expect(result).to be_success
          expect(result.external_id).to eq("145")
          expect(lago_client).to have_received(:post_with_response).with(query_request, headers).once
          expect(lago_client).to have_received(:post_with_response).once
        end

        context "when another QuickBooks invoice holds the number too" do
          let(:records) do
            [{"Id" => "99", "PrivateNote" => "Imported"}, {"Id" => "145", "PrivateNote" => "Lago Invoice: #{invoice.id}"}]
          end

          it "links the marked one" do
            expect(service_call.external_id).to eq("145")
            expect(lago_client).to have_received(:post_with_response).once
          end
        end
      end

      context "when the invoice uses a credit note credit" do
        let(:invoice) do
          create(
            :invoice,
            customer:,
            organization:,
            currency:,
            number:,
            fees_amount_cents: 10_000,
            taxes_amount_cents: 0,
            credit_notes_amount_cents: 1_500,
            total_amount_cents: 8_500
          )
        end
        let(:credit_note) { create(:credit_note, customer:, invoice: create(:invoice, customer:, organization:), organization:) }
        let(:credit) do
          create(:credit_note_credit, invoice:, credit_note:, amount_cents: 1_500, amount_currency: currency, organization:)
        end
        let(:credit_memo_resource) do
          create(:integration_resource, integration:, syncable: credit_note, resource_type: :credit_note, external_id: "2376")
        end
        let(:payment_query) do
          "SELECT Id, PrivateNote FROM Payment WHERE CustomerRef = '#{integration_customer.external_customer_id}' " \
            "AND TxnDate = '#{invoice.issuing_date.iso8601}'"
        end
        let(:payment_records) { [] }
        let(:application_response) do
          File.read(Rails.root.join("spec/fixtures/integration_aggregator/credit_notes/quickbooks_offset_payment_response.json"))
        end

        before do
          integration.update!(sync_credit_notes: true)
          credit
          credit_memo_resource
          allow(lago_client).to receive(:post_with_response)
            .with({action_name: "query-entities", input: {query: payment_query}}, headers)
            .and_return(nango_response({records: payment_records}.to_json))
          allow(lago_client).to receive(:post_with_response)
            .with(hash_including(action_name: "create-payment"), headers)
            .and_return(nango_response(application_response))
        end

        it "creates the invoice before the credit, then applies the credit memo to it" do
          expect { service_call }.to change(IntegrationResource.where(syncable_type: "Invoice"), :count).by(1)

          expect(lago_client).to have_received(:post_with_response)
            .with(hash_including(action_name: "quickbooks-create-invoice", input: hash_including("line" => [hash_including("amount" => 100)])), headers)
            .ordered
          expect(lago_client).to have_received(:post_with_response).with(
            {
              action_name: "create-payment",
              input: {
                "CustomerRef" => {"value" => integration_customer.external_customer_id},
                "TotalAmt" => 0,
                "TxnDate" => invoice.issuing_date.iso8601,
                "PrivateNote" => "Lago Credit Applied: #{credit.id}",
                "Line" => [
                  {"Amount" => 15, "LinkedTxn" => [{"TxnId" => "145", "TxnType" => "Invoice"}]},
                  {"Amount" => 15, "LinkedTxn" => [{"TxnId" => "2376", "TxnType" => "CreditMemo"}]}
                ]
              }
            },
            headers
          ).ordered
        end

        context "when the credit is already applied" do
          let(:payment_records) { [{"Id" => "2390", "PrivateNote" => "Lago Credit Applied: #{credit.id}"}] }

          it "records the link without applying it again" do
            expect { service_call }.to change(IntegrationResource.where(syncable_type: "Invoice"), :count).by(1)

            expect(lago_client).not_to have_received(:post_with_response).with(hash_including(action_name: "create-payment"), anything)
          end
        end

        context "when create-payment returns no id" do
          let(:application_response) { {}.to_json }

          it "fails without a link, so a retry applies the credit" do
            result = service_call

            expect_non_retryable_failure(result, "credit_application_id_missing", "QuickBooks returned no credit application id")
          end
        end

        context "when the credit note is not in QuickBooks yet" do
          let(:credit_memo_resource) { nil }

          it "raises credit_note_missing so the job waits for the memo, and sends nothing" do
            expect { service_call }.to raise_error(Integrations::Aggregator::BasePayload::Failure) { |error| expect(error.code).to eq("credit_note_missing") }
            expect(lago_client).not_to have_received(:post_with_response)
          end
        end

        context "when the integration does not sync credit notes" do
          let(:credit_memo_resource) { nil }

          before do
            integration.update!(sync_credit_notes: false)
            create(:quickbooks_collection_mapping, integration:, mapping_type: :credit_note, settings: {external_id: "QB-CN"})
          end

          it "still sends the invoice, with the credit on a credit notes line" do
            expect { service_call }.to change(IntegrationResource.where(syncable_type: "Invoice"), :count).by(1)

            expect(lago_client).to have_received(:post_with_response).with(
              hash_including(action_name: "quickbooks-create-invoice", input: hash_including("line" => include(hash_including("amount" => -15, "description" => "Credit notes")))),
              headers
            )
            expect(lago_client).not_to have_received(:post_with_response).with(hash_including(action_name: "create-payment"), anything)
          end
        end

        context "when the credit note was created before the customer was linked to QuickBooks" do
          let(:credit_memo_resource) { nil }
          let(:credit_note) do
            create(:credit_note, customer:, invoice: create(:invoice, customer:, organization:), organization:, created_at: integration_customer.created_at - 1.day)
          end

          before { create(:quickbooks_collection_mapping, integration:, mapping_type: :credit_note, settings: {external_id: "QB-CN"}) }

          it "sends the invoice without waiting, with the credit on a credit notes line" do
            expect { service_call }.to change(IntegrationResource.where(syncable_type: "Invoice"), :count).by(1)

            expect(lago_client).to have_received(:post_with_response).with(
              hash_including(action_name: "quickbooks-create-invoice", input: hash_including("line" => include(hash_including("amount" => -15, "description" => "Credit notes")))),
              headers
            )
            expect(lago_client).not_to have_received(:post_with_response).with(hash_including(action_name: "create-payment"), anything)
          end
        end

        context "when the credit note sync stopped retrying without a memo" do
          let(:credit_memo_resource) { nil }

          before { create(:quickbooks_collection_mapping, integration:, mapping_type: :credit_note, settings: {external_id: "QB-CN"}) }

          it "sends the invoice once the wait is over, with the credit on a credit notes line" do
            travel_to(credit_note.created_at + Integrations::Aggregator::Invoices::Payloads::Quickbooks::CREDIT_MEMO_WAIT + 1.minute) do
              expect { service_call }.to change(IntegrationResource.where(syncable_type: "Invoice"), :count).by(1)
            end

            expect(lago_client).to have_received(:post_with_response).with(
              hash_including(action_name: "quickbooks-create-invoice", input: hash_including("line" => include(hash_including("amount" => -15, "description" => "Credit notes")))),
              headers
            )
            expect(lago_client).not_to have_received(:post_with_response).with(hash_including(action_name: "create-payment"), anything)
          end
        end

        context "when the credit application lookup returns no records" do
          before do
            allow(lago_client).to receive(:post_with_response)
              .with({action_name: "query-entities", input: {query: payment_query}}, headers)
              .and_return(nango_response({}.to_json))
          end

          it "fails without applying or linking" do
            result = service_call

            expect_non_retryable_failure(result, "credit_application_lookup_failed", "Credit application lookup failed")
            expect(lago_client).not_to have_received(:post_with_response).with(hash_including(action_name: "create-payment"), anything)
          end
        end

        context "when a retry finds the invoice with one of two credits already applied" do
          let(:invoice) do
            create(
              :invoice,
              customer:,
              organization:,
              currency:,
              number:,
              fees_amount_cents: 10_000,
              taxes_amount_cents: 0,
              credit_notes_amount_cents: 2_000,
              total_amount_cents: 8_000
            )
          end
          let(:records) { [{"Id" => "145", "PrivateNote" => "Lago Invoice: #{invoice.id}"}] }
          let(:later_credit_note) { create(:credit_note, customer:, invoice: create(:invoice, customer:, organization:), organization:) }
          let(:later_credit) do
            create(:credit_note_credit, invoice:, credit_note: later_credit_note, amount_cents: 500, amount_currency: currency, organization:, created_at: 1.minute.from_now)
          end
          let(:payment_records) { [{"Id" => "2390", "PrivateNote" => "Lago Credit Applied: #{credit.id}"}] }

          before do
            later_credit
            create(:integration_resource, integration:, syncable: later_credit_note, resource_type: :credit_note, external_id: "2377")
          end

          it "applies only the missing credit to the existing invoice, then links it" do
            expect { service_call }.to change(IntegrationResource.where(syncable_type: "Invoice"), :count).by(1)

            expect(lago_client).not_to have_received(:post_with_response).with(hash_including(action_name: "quickbooks-create-invoice"), anything)
            expect(lago_client).to have_received(:post_with_response).with(hash_including(action_name: "create-payment"), headers).once
            expect(lago_client).to have_received(:post_with_response).with(
              hash_including(action_name: "create-payment", input: hash_including("PrivateNote" => "Lago Credit Applied: #{later_credit.id}")),
              headers
            )
            expect(IntegrationResource.find_by(syncable_id: invoice.id).external_id).to eq("145")
          end
        end
      end

      context "when another QuickBooks invoice holds the number" do
        let(:records) { [{"Id" => "99", "PrivateNote" => "Imported"}] }

        it "fails with number_conflict and creates nothing" do
          result = service_call

          expect_non_retryable_failure(result, "number_conflict", "Another QuickBooks invoice already holds the number LAGO-202611-0001")
          expect(lago_client).not_to have_received(:post_with_response).with(hash_including(action_name: "quickbooks-create-invoice"), anything)
        end

        context "when it has no note" do
          let(:records) { [{"Id" => "99"}] }

          it "fails with number_conflict and creates nothing" do
            result = service_call

            expect_non_retryable_failure(result, "number_conflict", "Another QuickBooks invoice already holds the number LAGO-202611-0001")
            expect(lago_client).not_to have_received(:post_with_response).with(hash_including(action_name: "quickbooks-create-invoice"), anything)
          end
        end
      end

      context "with an invoice number longer than QuickBooks takes" do
        let(:number) { "LAGO-202611-0000000001" }
        let(:query) { "SELECT Id, PrivateNote FROM Invoice WHERE DocNumber = 'LAGO2026110000000001'" }

        it "looks it up and creates it without the dashes" do
          expect { service_call }.to change(IntegrationResource, :count).by(1)

          expect(lago_client).to have_received(:post_with_response).with(query_request, headers).once
          expect(lago_client).to have_received(:post_with_response)
            .with(hash_including(action_name: "quickbooks-create-invoice", input: hash_including("docNumber" => "LAGO2026110000000001")), headers).once
        end

        context "when another QuickBooks invoice holds the number without the dashes" do
          let(:records) { [{"Id" => "99", "PrivateNote" => "Imported"}] }

          it "fails with number_conflict and creates nothing" do
            result = service_call

            expect_non_retryable_failure(result, "number_conflict", "Another QuickBooks invoice already holds the number LAGO2026110000000001")
            expect(lago_client).not_to have_received(:post_with_response).with(hash_including(action_name: "quickbooks-create-invoice"), anything)
          end
        end
      end

      context "with an invoice number longer than QuickBooks takes even without its dashes" do
        let(:number) { "LAGOBILLIN-202611-100001" }
        let(:query) do
          "SELECT Id, PrivateNote FROM Invoice WHERE CustomerRef = '#{integration_customer.external_customer_id}' " \
            "AND TxnDate = '#{invoice.issuing_date.iso8601}'"
        end
        let(:records) { [{"Id" => "98", "PrivateNote" => "Lago Invoice: another"}] }

        it "looks it up by its note among the customer's invoices of the day and creates it without the number" do
          expect { service_call }.to change(IntegrationResource, :count).by(1)

          expect(lago_client).to have_received(:post_with_response).with(query_request, headers).once
          expect(lago_client).to have_received(:post_with_response)
            .with(hash_including(action_name: "quickbooks-create-invoice", input: hash_excluding("docNumber")), headers).once
        end

        context "when the QuickBooks invoice of this Lago invoice exists" do
          let(:records) { [{"Id" => "98", "PrivateNote" => "Lago Invoice: another"}, {"Id" => "145", "PrivateNote" => "Lago Invoice: #{invoice.id}"}] }

          it "links it without creating anything" do
            expect { service_call }.to change(IntegrationResource, :count).by(1)

            expect(IntegrationResource.find_by(syncable_id: invoice.id).external_id).to eq("145")
            expect(lago_client).not_to have_received(:post_with_response).with(hash_including(action_name: "quickbooks-create-invoice"), anything)
          end

          context "when the Lago invoice was voided before the retry" do
            before { invoice.update!(status: :voided) }

            it "finds it by its note, links it and voids it" do
              expect { service_call }.to have_enqueued_job(Integrations::Aggregator::Invoices::VoidJob).with(invoice:)
              expect(lago_client).to have_received(:post_with_response).with(query_request, headers).once
              expect(IntegrationResource.find_by(syncable_id: invoice.id).external_id).to eq("145")
            end
          end
        end
      end

      context "when the number holds a quote and a backslash" do
        let(:number) { "LAGO-O'B\\1" }
        let(:query) do
          "SELECT Id, PrivateNote FROM Invoice WHERE DocNumber = 'LAGO-O\\'B\\\\1'"
        end

        it "escapes them in the lookup query" do
          expect(service_call).to be_success
          expect(lago_client).to have_received(:post_with_response).with(query_request, headers).once
        end
      end

      context "when the lookup returns no records list" do
        before do
          allow(lago_client).to receive(:post_with_response)
            .with(query_request, headers).and_return(nango_response({}.to_json))
        end

        it "fails without creating anything" do
          result = service_call

          expect_non_retryable_failure(result, "invoice_lookup_failed", "QuickBooks invoice lookup failed")
          expect(lago_client).not_to have_received(:post_with_response).with(hash_including(action_name: "quickbooks-create-invoice"), anything)
        end
      end

      context "when the invoice is a product catalog invoice" do
        before { invoice.update!(invoice_type: :contract) }

        it "does not send it" do
          expect(service_call).to be_success
          expect(lago_client).not_to have_received(:post_with_response)
        end
      end

      context "when the invoice is already synced" do
        before { create(:integration_resource, integration:, syncable: invoice) }

        it "does not send it" do
          expect { service_call }.not_to change(IntegrationResource, :count)
          expect(lago_client).not_to have_received(:post_with_response)
        end
      end

      context "when the throttle budget is spent" do
        before { allow(limiter).to receive(:check).and_return(false) }

        it "raises NextWindowThrottlingError without calling Nango" do
          expect { service_call }.to raise_error(BaseService::NextWindowThrottlingError)
          expect(lago_client).not_to have_received(:post_with_response)
        end
      end

      context "when the invoice fails a send check" do
        shared_examples "a refused QuickBooks invoice" do |code|
          it "refuses it with #{code} before any Nango call" do
            result = service_call

            expect(lago_client).not_to have_received(:post_with_response)
            expect_non_retryable_failure(result, code, code.humanize)
          end
        end

        context "with a currency of three decimals" do
          let(:currency) { "KWD" }

          it_behaves_like "a refused QuickBooks invoice", "unsupported_currency"
        end

        context "without a tax mapping" do
          let(:integration_collection_mapping1) { nil }

          it_behaves_like "a refused QuickBooks invoice", "invalid_mapping"
        end

        context "when the mapped tax code now carries a rate" do
          before do
            integration_collection_mapping1
            tax_code.update!(tax_rate: 8.375)
          end

          it_behaves_like "a refused QuickBooks invoice", "tax_rate_must_be_zero"
        end

        context "when the amount columns do not add up" do
          let(:total_amount_cents) { 9_999 }

          it_behaves_like "a refused QuickBooks invoice", "amount_mismatch"
        end
      end

      context "when a Nango call fails" do
        let(:http_error) { LagoHttpClient::HttpError.new(error_code, error_body, nil) }

        shared_examples "a QuickBooks rate limit" do |action|
          before do
            allow(lago_client).to receive(:post_with_response)
              .with(hash_including(action_name: action), headers).and_raise(http_error)
          end

          it "raises NextWindowThrottlingError on #{action} without a webhook or a link" do
            expect { service_call }.to raise_error(BaseService::NextWindowThrottlingError)
            expect(SendWebhookJob).not_to have_been_enqueued
            expect(IntegrationResource.where(syncable_id: invoice.id)).to be_empty
          end
        end

        context "when QuickBooks answers 429" do
          let(:error_code) { 429 }
          let(:error_body) { {error: {message: "Too Many Requests"}}.to_json }

          it_behaves_like "a QuickBooks rate limit", "query-entities"
          it_behaves_like "a QuickBooks rate limit", "quickbooks-create-invoice"
        end

        context "when the action fails with ThrottleExceeded" do
          let(:error_code) { 500 }
          let(:error_body) do
            {error: {payload: {Fault: {Error: [{Message: "message=ThrottleExceeded; errorCode=003001; statusCode=429"}], type: "ThrottlingFault"}}}}.to_json
          end

          it_behaves_like "a QuickBooks rate limit", "quickbooks-create-invoice"
        end

        context "when QuickBooks refuses the invoice with a validation fault" do
          let(:error_code) { 424 }
          let(:error_body) { fixture("quickbooks_fault_response.json") }
          let(:fault_message) do
            "A business validation error has occurred while processing your request: " \
              "Business Validation Error: Invoice currency EUR is not the currency of customer 58."
          end

          before do
            allow(lago_client).to receive(:post_with_response).with(create_request, headers).and_raise(http_error)
          end

          it "fails without a retry, with the Fault message and detail" do
            result = service_call

            expect_non_retryable_failure(result, "Validation error", fault_message)
            expect(lago_client).to have_received(:post_with_response).with(create_request, headers).once
          end

          context "when the failure is logged" do
            let(:logged) { [] }

            before do
              allow(Rails.logger).to receive(:warn) { |message| logged << message.to_s }
            end

            it "logs it without the Nango body or the realm id" do
              service_call

              line = logged.find { |message| message.start_with?("QuickBooks invoice sync failed") }
              expect(line).to include('"status":424', %("organization_id":"#{organization.id}"))
              expect(line).not_to include("Business Validation Error")
              expect(line).not_to include("1234567890")
            end
          end

          context "when the fault errors carry other messages" do
            let(:error_body) { {error: {code: "script_http_error", payload: {Fault: {Error: fault_errors, type: "ValidationFault"}}}}.to_json }

            context "when the detail equals the message" do
              let(:fault_errors) { [{Message: "Same", Detail: "Same"}] }

              it "sends the message once" do
                expect_non_retryable_failure(service_call, "Validation error", "Same")
              end
            end

            context "when there is only a message" do
              let(:fault_errors) { [{Message: "Only message"}] }

              it "sends the message" do
                expect_non_retryable_failure(service_call, "Validation error", "Only message")
              end
            end

            context "when there is only a detail" do
              let(:fault_errors) { [{Detail: "Only detail"}] }

              it "sends the detail" do
                expect_non_retryable_failure(service_call, "Validation error", "Only detail")
              end
            end

            context "when there are two errors" do
              let(:fault_errors) { [{Message: "First", Detail: "First reason"}, {Message: "Second", Detail: "Second reason"}] }

              it "joins them" do
                expect_non_retryable_failure(service_call, "Validation error", "First: First reason. Second: Second reason")
              end
            end

            context "when no error carries a message or a detail" do
              let(:error_code) { 424 }
              let(:fault_errors) { [{code: "6000"}] }

              it "fails without a retry, with the Nango message" do
                expect_non_retryable_failure(service_call, "Validation error", error_body)
              end
            end

            context "when the error list is empty" do
              let(:error_code) { 424 }
              let(:fault_errors) { [] }

              it "fails without a retry, with the Nango message" do
                expect_non_retryable_failure(service_call, "Validation error", error_body)
              end
            end
          end

          context "when the fault comes with a server error" do
            let(:error_code) { 500 }

            it "raises it for a retry" do
              expect { service_call }.to raise_error(http_error)
              expect(IntegrationResource.where(syncable_id: invoice.id)).to be_empty
            end
          end
        end

        context "when QuickBooks answers with a system fault" do
          let(:error_code) { 424 }
          let(:error_body) do
            {error: {code: "script_http_error", payload: {Fault: {Error: [{Message: "An application error has occurred", code: "10000"}], type: "SystemFault"}}}}.to_json
          end

          before do
            allow(lago_client).to receive(:post_with_response).with(create_request, headers).and_raise(http_error)
          end

          it "raises it for a retry" do
            expect { service_call }.to raise_error(http_error)
            expect(IntegrationResource.where(syncable_id: invoice.id)).to be_empty
          end
        end

        context "when it is a server error" do
          let(:error_code) { 502 }
          let(:error_body) { {error: {message: "Bad gateway"}}.to_json }

          before do
            allow(lago_client).to receive(:post_with_response).with(create_request, headers).and_raise(http_error)
          end

          it "raises it for a retry with a webhook" do
            expect { service_call }.to raise_error(http_error)
            expect(SendWebhookJob).to have_been_enqueued.exactly(:once)
            expect(IntegrationResource.where(syncable_id: invoice.id)).to be_empty
          end
        end

        context "when it is a client error without a fault" do
          let(:error_code) { 400 }
          let(:error_body) { File.read(Rails.root.join("spec/fixtures/integration_aggregator/error_response.json")) }

          before do
            allow(lago_client).to receive(:post_with_response).with(query_request, headers).and_raise(http_error)
          end

          it "returns a non-retryable failure with a webhook" do
            result = service_call

            expect(result.error).to be_a(BaseService::NonRetryableFailure)
            expect(SendWebhookJob).to have_been_enqueued.exactly(:once)
          end
        end
      end
    end
  end
end
