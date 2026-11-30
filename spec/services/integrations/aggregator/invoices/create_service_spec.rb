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

  let_it_be(:organization) { create_default(:organization) }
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
      let(:action_name) { "quickbooks-create-invoice" }
      let(:headers) do
        {
          "Connection-Id" => "quickbooks-test-connection",
          "Authorization" => "Bearer #{ENV["NANGO_SECRET_KEY"]}",
          "Provider-Config-Key" => "quickbooks"
        }
      end
      let(:params) do
        Integrations::Aggregator::Invoices::Payloads::Factory.new_instance(integration_customer:, invoice:).body
      end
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
      let(:response) { instance_double(Net::HTTPOK) }
      let(:body) { File.read(Rails.root.join("spec/fixtures/integration_aggregator/invoices/quickbooks_success_hash_response.json")) }

      before do
        allow(Throttling).to receive(:for).and_call_original
        allow(Throttling).to receive(:for).with(:quickbooks).and_return(limiter)
        allow(limiter).to receive(:check).and_return(true)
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

      context "when QuickBooks creates the invoice" do
        before do
          allow(lago_client).to receive(:post_with_response).with({action_name:, input: params}, headers).and_return(response)
          allow(response).to receive(:body).and_return(body)
        end

        it "posts the payload to quickbooks-create-invoice and records the integration resource" do
          result = nil

          expect { result = service_call }.to change(IntegrationResource, :count).by(1)

          expect(params).to be_a(Hash)
          expect(lago_client).to have_received(:post_with_response).with({action_name: "quickbooks-create-invoice", input: params}, headers).once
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

        it "throttles QuickBooks calls" do
          service_call

          expect(limiter).to have_received(:check).once
        end

        it_behaves_like "throttles!", :quickbooks

        context "when the throttle budget is spent" do
          before { allow(limiter).to receive(:check).and_return(false) }

          it "raises NextWindowThrottlingError without calling Nango" do
            expect { service_call }.to raise_error(BaseService::NextWindowThrottlingError)
            expect(lago_client).not_to have_received(:post_with_response)
          end
        end
      end

      context "when the invoice is a product catalog invoice" do
        before do
          invoice.update!(invoice_type: :contract)
          allow(lago_client).to receive(:post_with_response)
        end

        it "does not send it" do
          expect(service_call).to be_success
          expect(lago_client).not_to have_received(:post_with_response)
        end
      end

      context "when the invoice is already synced" do
        before do
          create(:integration_resource, integration:, syncable: invoice)
          allow(lago_client).to receive(:post_with_response)
        end

        it "does not send it" do
          expect { service_call }.not_to change(IntegrationResource, :count)
          expect(lago_client).not_to have_received(:post_with_response)
        end
      end

      context "when the invoice fails a send check" do
        before { allow(lago_client).to receive(:post_with_response) }

        shared_examples "a refused QuickBooks invoice" do |code|
          it "refuses it with #{code} before any Nango call" do
            result = service_call

            expect(lago_client).not_to have_received(:post_with_response)
            expect(result).not_to be_success
            expect(result.error).to be_a(BaseService::NonRetryableFailure)
            expect(result.error.code).to eq(code)
            expect_error_webhook(code, code.humanize)
            expect(IntegrationResource.where(syncable_id: invoice.id)).to be_empty
          end
        end

        context "with a currency of three decimals" do
          let(:currency) { "KWD" }

          it_behaves_like "a refused QuickBooks invoice", "unsupported_currency"
        end

        context "with a 22-character number" do
          let(:number) { "LAGO-202611-0000000001" }

          it_behaves_like "a refused QuickBooks invoice", "document_number_too_long"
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

      context "when QuickBooks refuses the invoice" do
        before do
          allow(lago_client).to receive(:post_with_response).with({action_name:, input: params}, headers).and_return(response)
          allow(response).to receive(:body).and_return(body)
        end

        context "with a currency mismatch" do
          let(:body) { File.read(Rails.root.join("spec/fixtures/integration_aggregator/invoices/quickbooks_currency_mismatch_response.json")) }

          it "returns a non-retryable failure with one webhook and no integration resource" do
            result = nil

            expect { result = service_call }.not_to change(IntegrationResource, :count)

            expect(result).not_to be_success
            expect(result.error).to be_a(BaseService::NonRetryableFailure)
            expect(result.error.code).to eq("currency_mismatch")
            expect(result.error.error_message).to eq("Invoice currency EUR differs from QuickBooks customer currency USD")
            expect(result.external_id).to be_nil
            expect_error_webhook("currency_mismatch", "Invoice currency EUR differs from QuickBooks customer currency USD")
          end
        end

        context "with a currency mismatch without validation errors" do
          let(:body) { {"succeededInvoices" => [], "failedInvoices" => [{"code" => "currency_mismatch"}]}.to_json }

          it "uses the humanized code as message" do
            result = service_call

            expect(result.error.code).to eq("currency_mismatch")
            expect(result.error.error_message).to eq("Currency mismatch")
            expect_error_webhook("currency_mismatch", "Currency mismatch")
          end
        end

        context "with another failed invoice code" do
          let(:body) do
            {
              "succeededInvoices" => [],
              "failedInvoices" => [{"code" => "duplicate_number", "validation_errors" => [{"Message" => "Duplicate Document Number"}]}]
            }.to_json
          end

          it "keeps the validation error path" do
            result = nil

            expect { result = service_call }.not_to change(IntegrationResource, :count)

            expect(result).to be_success
            expect_error_webhook("Validation error", "Duplicate Document Number")
          end
        end
      end

      context "when the Nango call fails" do
        let(:http_error) { LagoHttpClient::HttpError.new(error_code, error_body, nil) }

        before do
          allow(lago_client).to receive(:post_with_response).with({action_name:, input: params}, headers).and_raise(http_error)
        end

        context "when QuickBooks answers 429" do
          let(:error_code) { 429 }
          let(:error_body) { {error: {message: "Too Many Requests"}}.to_json }

          it "raises NextWindowThrottlingError without a webhook" do
            expect { service_call }.to raise_error(BaseService::NextWindowThrottlingError)
            expect(SendWebhookJob).not_to have_been_enqueued
          end
        end

        context "when the action fails with ThrottleExceeded" do
          let(:error_code) { 500 }
          let(:error_body) do
            {error: {payload: {Error: [{Message: "message=ThrottleExceeded; errorCode=003001; statusCode=429"}]}}}.to_json
          end

          it "raises NextWindowThrottlingError without a webhook" do
            expect { service_call }.to raise_error(BaseService::NextWindowThrottlingError)
            expect(SendWebhookJob).not_to have_been_enqueued
          end
        end

        context "when it is a client error" do
          let(:error_code) { 400 }
          let(:error_body) { File.read(Rails.root.join("spec/fixtures/integration_aggregator/error_response.json")) }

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
