# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::CreditNotes::CreateService do
  subject(:service_call) { described_class.call(credit_note: credit_note.reload) }

  let(:service) { described_class.new(credit_note: credit_note.reload) }
  let(:lago_client) { instance_double(LagoHttpClient::Client) }
  let(:endpoint) { "https://api.nango.dev/action/trigger" }
  let(:action_name) { "netsuite-create-credit-note" }
  let(:charge) { create(:standard_charge, billable_metric:) }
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
  let(:credit_note) do
    create(
      :credit_note,
      customer:,
      invoice:,
      status: "finalized",
      organization:,
      coupons_adjustment_amount_cents: 2000,
      taxes_amount_cents: 8000
    )
  end
  let(:fee_sub) do
    create(
      :fee,
      invoice:
    )
  end
  let(:minimum_commitment_fee) do
    create(
      :minimum_commitment_fee,
      invoice:
    )
  end
  let(:charge_fee) do
    create(
      :charge_fee,
      invoice:,
      charge:,
      units: 2,
      precise_unit_amount: 4.12
    )
  end
  let(:credit_note_item3) { create(:credit_note_item, credit_note:, fee: charge_fee, amount_cents: 212) }
  let(:headers) do
    {
      "Connection-Id" => integration.connection_id,
      "Authorization" => "Bearer #{ENV["NANGO_SECRET_KEY"]}",
      "Provider-Config-Key" => "netsuite-tba"
    }
  end
  let(:params) do
    {
      "type" => "creditmemo",
      "isDynamic" => true,
      "columns" => {
        "tranid" => credit_note.number,
        "entity" => integration_customer.external_customer_id,
        "taxregoverride" => true,
        "taxdetailsoverride" => true,
        "otherrefnum" => credit_note.number,
        "custbody_ava_disable_tax_calculation" => true,
        "custbody_lago_id" => credit_note.id,
        "tranId" => credit_note.id
      },
      "lines" => [
        {
          "sublistId" => "item",
          "lineItems" => [
            {
              "item" => "m2",
              "account" => "m22",
              "quantity" => 1,
              "rate" => 2.12,
              "taxdetailsreference" => anything,
              "description" => charge_fee.item_name
            },
            {
              "item" => "2",
              "account" => "22",
              "quantity" => 1,
              "rate" => -20.0,
              "taxdetailsreference" => "coupon_item",
              "description" => description
            }
          ]
        }
      ],
      "options" => {
        "ignoreMandatoryFields" => false,
        "fullCreditNotePayload" => {
          "credit_note_payload" => hash_including(
            lago_id: credit_note.id,
            billing_entity_code: invoice.billing_entity.code,
            sequential_id: credit_note.sequential_id,
            number: credit_note.number,
            lago_invoice_id: invoice.id,
            invoice_number: invoice.number,
            issuing_date: credit_note.issuing_date&.iso8601,
            credit_status: credit_note.credit_status,
            refund_status: credit_note.refund_status,
            reason: credit_note.reason,
            description: credit_note.description,
            currency: credit_note.currency,
            total_amount_cents: credit_note.total_amount_cents,
            precise_total_amount_cents: credit_note.precise_total&.to_s,
            taxes_amount_cents: credit_note.taxes_amount_cents,
            precise_taxes_amount_cents: credit_note.precise_taxes_amount_cents&.to_s,
            sub_total_excluding_taxes_amount_cents: credit_note.sub_total_excluding_taxes_amount_cents,
            balance_amount_cents: credit_note.balance_amount_cents,
            credit_amount_cents: credit_note.credit_amount_cents,
            refund_amount_cents: credit_note.refund_amount_cents,
            offset_amount_cents: credit_note.offset_amount_cents,
            coupons_adjustment_amount_cents: credit_note.coupons_adjustment_amount_cents,
            taxes_rate: credit_note.taxes_rate,
            created_at: credit_note.created_at.iso8601,
            updated_at: credit_note.updated_at.iso8601,
            customer: hash_including(
              lago_id: customer.id,
              external_id: customer.external_id,
              name: customer.name,
              integration_customers: anything
            ),
            items: credit_note.items.map do |item|
              hash_including(
                lago_id: item.id
              )
            end,
            applied_taxes: anything
          )
        }
      }
    }
  end
  let(:description) { credit_note.invoice.credits.coupon_kind.map(&:item_name).join(",") }
  let(:integration) { create(:netsuite_integration, organization:) }
  let(:integration_customer) { create(:netsuite_customer, integration:, customer:) }

  let_it_be(:organization, refind: true) { create_default(:organization) }

  before_all do
    create_default(:plan)
  end

  let_it_be(:customer) { create_default(:customer, organization:) }
  let_it_be(:add_on) { create(:add_on, organization:) }
  let_it_be(:billable_metric) { create(:billable_metric, organization:) }

  before do
    allow(LagoHttpClient::Client).to receive(:new)
      .with(endpoint, retries_on: [OpenSSL::SSL::SSLError])
      .and_return(lago_client)

    integration_customer
    charge
    credit_note
    integration_collection_mapping1
    integration_collection_mapping2
    integration_collection_mapping3
    integration_collection_mapping4
    integration_collection_mapping5
    integration_mapping_add_on
    integration_mapping_bm
    fee_sub
    minimum_commitment_fee
    charge_fee

    if credit_note
      credit_note_item3
      credit_note.reload
    end

    integration.sync_credit_notes = true
    integration.save!
  end

  describe "#call_async" do
    subject(:service_call_async) { described_class.new(credit_note:).call_async }

    context "when credit_note exists" do
      it "enqueues credit_note create job" do
        expect { service_call_async }.to enqueue_job(Integrations::Aggregator::CreditNotes::CreateJob)
      end
    end

    context "when credit_note does not exist" do
      let(:credit_note) { nil }

      it "returns an error" do
        result = service_call_async

        expect(result).not_to be_success
        expect(result.error.error_code).to eq("credit_note_not_found")
      end
    end
  end

  describe "#call" do
    context "when the credit note is on a product catalog invoice" do
      before do
        invoice.update!(invoice_type: :contract)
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
      let(:response) { instance_double(Net::HTTPOK, body: File.read(Rails.root.join("spec/fixtures/integration_aggregator/credit_notes/success_hash_response.json"))) }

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
      let(:response) { instance_double(Net::HTTPOK, body: File.read(Rails.root.join("spec/fixtures/integration_aggregator/credit_notes/success_hash_response.json"))) }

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

    context "when integration_credit_note exists" do
      let(:integration_credit_note) do
        create(:integration_resource, integration:, syncable: credit_note, resource_type: "credit_note")
      end

      let(:response) { instance_double(Net::HTTPOK) }

      before do
        allow(lago_client).to receive(:post_with_response).with({action_name:, input: params}, headers).and_return(response)
        integration_credit_note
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
        context "when credit note is succesfully created" do
          let(:body) do
            path = Rails.root.join("spec/fixtures/integration_aggregator/credit_notes/success_hash_response.json")
            File.read(path)
          end

          it "returns external id" do
            result = service_call

            expect(result).to be_success
            expect(result.external_id).to eq("e5a62e05-e192-489f-8965-e01b597b523b")
          end

          it "creates integration resource object" do
            expect { service_call }
              .to change(IntegrationResource, :count).by(1)

            integration_resource = IntegrationResource.order(created_at: :desc).first

            expect(integration_resource.syncable_id).to eq(credit_note.id)
            expect(integration_resource.syncable_type).to eq("CreditNote")
            expect(integration_resource.resource_type).to eq("credit_note")
          end

          it_behaves_like "throttles!", :anrok, :netsuite, :xero
        end

        context "when credit note is not created" do
          let(:body) do
            path = Rails.root.join("spec/fixtures/integration_aggregator/credit_notes/failure_hash_response.json")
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
          path = Rails.root.join("spec/fixtures/integration_aggregator/credit_notes/success_string_response.json")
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

          expect(integration_resource.syncable_id).to eq(credit_note.id)
          expect(integration_resource.syncable_type).to eq("CreditNote")
          expect(integration_resource.resource_type).to eq("credit_note")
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

        it "does not return an error" do
          expect { service_call }.not_to raise_error
        end

        it "enqueues a SendWebhookJob" do
          expect { service_call }.to have_enqueued_job(SendWebhookJob)
        end

        it_behaves_like "throttles!", :anrok, :netsuite, :xero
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
      let(:action_name) { "xero-create-credit-note" }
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
        path = Rails.root.join("spec/fixtures/integration_aggregator/credit_notes/success_hash_response.json")
        File.read(path)
      end

      before do
        allow(lago_client).to receive(:post_with_response).with({action_name:, input: params}, headers).and_return(response)
        allow(response).to receive(:body).and_return(body)
      end

      it "sends error webhook" do
        expect { service_call }.to have_enqueued_job(SendWebhookJob)
      end

      it "returns result" do
        expect(service_call).to be_a(described_class::Result)
      end

      it_behaves_like "throttles!", :anrok, :netsuite, :xero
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
      let(:tax_code) { create(:integration_item, integration:, item_type: :tax, tax_rate: 0, external_id: "TAX-0") }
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
      let(:integration_mapping_add_on) { nil }
      let(:integration_mapping_bm) { nil }
      let(:invoice) { create(:invoice, customer:, organization:, currency: "USD", number: "LAGO-0001") }
      let(:credit_note) do
        create(
          :credit_note,
          customer:,
          invoice:,
          status: "finalized",
          organization:,
          total_amount_cents: 10_000,
          total_amount_currency: "USD",
          taxes_amount_cents: 0
        )
      end
      let(:credit_note_item3) do
        create(:credit_note_item, credit_note:, fee: fee_sub, amount_cents: 10_000, precise_amount_cents: 10_000)
      end
      let(:limiter) { instance_double(Throttling::Base) }
      let(:query) { "SELECT Id, PrivateNote FROM CreditMemo WHERE DocNumber = 'LAGO-0001-CN001'" }
      let(:records) { [] }
      let(:auto_apply_credit) { false }
      let(:create_response) do
        File.read(Rails.root.join("spec/fixtures/integration_aggregator/credit_notes/quickbooks_create_credit_memo_response.json"))
      end

      before do
        allow(Throttling).to receive(:for).and_call_original
        allow(Throttling).to receive(:for).with(:quickbooks).and_return(limiter)
        allow(limiter).to receive(:check).and_return(true)
        allow(Integrations::Aggregator::FetchQuickbooksPreferencesService).to receive(:call).and_return(
          Integrations::Aggregator::FetchQuickbooksPreferencesService::Result.new.tap { |r| r.auto_apply_credit = auto_apply_credit }
        )

        allow(lago_client).to receive(:post_with_response)
          .with(hash_including(action_name: "query-entities", input: {query:}), headers)
          .and_return(instance_double(Net::HTTPOK, body: {records:}.to_json))
        allow(lago_client).to receive(:post_with_response)
          .with(hash_including(action_name: "quickbooks-create-credit-memo"), headers)
          .and_return(instance_double(Net::HTTPOK, body: create_response))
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

      def expect_not_created
        expect(lago_client).not_to have_received(:post_with_response)
          .with(hash_including(action_name: "quickbooks-create-credit-memo"), anything)
      end

      context "when no QuickBooks credit memo holds the number" do
        it "looks it up, creates it with its tax and the Lago marker, then records the link" do
          result = nil

          expect { result = service_call }.to change(IntegrationResource, :count).by(1)

          expect(lago_client).to have_received(:post_with_response)
            .with({action_name: "query-entities", input: {query:}}, headers).ordered
          expect(lago_client).to have_received(:post_with_response)
            .with(
              hash_including(
                action_name: "quickbooks-create-credit-memo",
                input: hash_including(
                  "docNumber" => "LAGO-0001-CN001",
                  "privateNote" => "Lago Credit Note: #{credit_note.id}",
                  "requestId" => credit_note.id,
                  "txnTaxDetail" => {"txnTaxCodeRef" => {"value" => "TAX-0"}, "totalTax" => 0}
                )
              ),
              headers
            ).ordered
          expect(limiter).to have_received(:check).twice
          expect(result.external_id).to eq("2376")
          expect(IntegrationResource.order(created_at: :desc).first).to have_attributes(
            integration_id: integration.id,
            external_id: "2376",
            syncable_id: credit_note.id,
            syncable_type: "CreditNote",
            resource_type: "credit_note"
          )
        end
      end

      context "when the QuickBooks credit memo of this credit note exists" do
        let(:records) do
          [{"Id" => "99", "PrivateNote" => "Imported"}, {"Id" => "2376", "PrivateNote" => "Lago Credit Note: #{credit_note.id}"}]
        end

        it "records the link without creating anything" do
          expect { service_call }.to change(IntegrationResource, :count).by(1)

          expect(IntegrationResource.find_by(syncable_id: credit_note.id).external_id).to eq("2376")
          expect_not_created
        end
      end

      context "when an invoice in QuickBooks already used a credit of the credit note" do
        before do
          later_invoice = create(:invoice, customer:, organization:)
          create(:credit_note_credit, invoice: later_invoice, credit_note:, organization:)
          create(:integration_resource, integration:, syncable: later_invoice, resource_type: :invoice)
        end

        it "sends credit_already_used and creates no memo, since the credit is on that invoice's line" do
          expect { service_call }.not_to change(IntegrationResource, :count)

          expect_error_webhook(
            "credit_already_used", "A credit of this credit note is already on the Credit notes line of a QuickBooks invoice"
          )
          expect_not_created
        end

        context "when the memo of this credit note already exists" do
          let(:records) { [{"Id" => "2376", "PrivateNote" => "Lago Credit Note: #{credit_note.id}"}] }

          it "still links it" do
            expect { service_call }.to change(IntegrationResource, :count).by(1)
          end
        end
      end

      context "with a credit note number longer than QuickBooks takes" do
        let(:invoice) { create(:invoice, customer:, organization:, currency: "USD", number: "LAGO-ABCDEFGHIJK") }
        let(:query) do
          "SELECT Id, PrivateNote FROM CreditMemo WHERE CustomerRef = '#{integration_customer.external_customer_id}' " \
            "AND TxnDate = '#{credit_note.issuing_date.strftime("%Y-%m-%d")}'"
        end
        let(:records) { [{"Id" => "98", "PrivateNote" => "Imported"}] }

        it "looks it up by its note among the customer's memos of the day and creates it without the number" do
          expect { service_call }.to change(IntegrationResource, :count).by(1)

          expect(lago_client).to have_received(:post_with_response)
            .with({action_name: "query-entities", input: {query:}}, headers)
          expect(lago_client).to have_received(:post_with_response)
            .with(hash_including(action_name: "quickbooks-create-credit-memo", input: hash_excluding("docNumber")), headers)
        end

        context "when the memo of this credit note exists" do
          let(:records) { [{"Id" => "2376", "PrivateNote" => "Lago Credit Note: #{credit_note.id}"}] }

          it "links it without creating anything" do
            expect { service_call }.to change(IntegrationResource, :count).by(1)

            expect(IntegrationResource.find_by(syncable_id: credit_note.id).external_id).to eq("2376")
            expect_not_created
          end
        end
      end

      context "when another QuickBooks credit memo holds the number" do
        let(:records) { [{"Id" => "99", "PrivateNote" => "Imported"}] }

        it "sends number_conflict and creates nothing" do
          expect { service_call }.not_to change(IntegrationResource, :count)

          expect_error_webhook("number_conflict", "Another QuickBooks credit memo already holds the number LAGO-0001-CN001")
          expect_not_created
        end
      end

      context "when the lookup returns no records" do
        before do
          allow(lago_client).to receive(:post_with_response)
            .with(hash_including(action_name: "query-entities"), headers)
            .and_return(instance_double(Net::HTTPOK, body: {}.to_json))
        end

        it "sends credit_memo_lookup_failed and creates nothing" do
          expect { service_call }.not_to change(IntegrationResource, :count)

          expect_error_webhook("credit_memo_lookup_failed", "QuickBooks credit memo lookup failed")
          expect_not_created
        end
      end

      context "when quickbooks-create-credit-memo returns no id" do
        let(:create_response) { {}.to_json }

        it "sends credit_memo_id_missing without a link" do
          expect { service_call }.not_to change(IntegrationResource, :count)

          expect_error_webhook("credit_memo_id_missing", "QuickBooks returned no credit memo id")
        end
      end

      context "when QuickBooks answers 429" do
        before do
          allow(lago_client).to receive(:post_with_response)
            .with(hash_including(action_name: "quickbooks-create-credit-memo"), headers)
            .and_raise(LagoHttpClient::HttpError.new(429, {error: {message: "Too Many Requests"}}.to_json, nil))
        end

        it "waits for the next window without a webhook or a link" do
          expect { service_call }.to raise_error(BaseService::NextWindowThrottlingError)

          expect(SendWebhookJob).not_to have_been_enqueued
          expect(IntegrationResource.where(syncable_id: credit_note.id)).to be_empty
        end
      end

      context "when QuickBooks applies open credits by itself" do
        let(:auto_apply_credit) { true }

        it "raises quickbooks_auto_apply_credit_on so the job retries it, and calls nothing" do
          expect { service_call }.to raise_error(Integrations::Aggregator::BasePayload::Failure) { |error| expect(error.code).to eq("quickbooks_auto_apply_credit_on") }
          expect(lago_client).not_to have_received(:post_with_response)
        end
      end

      context "with an offset" do
        let(:credit_note) do
          create(
            :credit_note,
            customer:,
            invoice:,
            status: "finalized",
            organization:,
            total_amount_cents: 10_000,
            total_amount_currency: "USD",
            taxes_amount_cents: 0,
            credit_amount_cents: 7_000,
            offset_amount_cents: 3_000,
            balance_amount_cents: 7_000
          )
        end
        let(:invoice_resource) { create(:integration_resource, integration:, syncable: invoice, resource_type: :invoice, external_id: "2383") }
        let(:payment_query) do
          "SELECT Id, PrivateNote FROM Payment WHERE CustomerRef = '#{integration_customer.external_customer_id}' " \
            "AND TxnDate = '#{credit_note.issuing_date.iso8601}'"
        end
        let(:payment_records) { [] }
        let(:offset_response) do
          File.read(Rails.root.join("spec/fixtures/integration_aggregator/credit_notes/quickbooks_offset_payment_response.json"))
        end

        before do
          invoice_resource
          allow(lago_client).to receive(:post_with_response)
            .with(hash_including(action_name: "query-entities", input: {query: payment_query}), headers)
            .and_return(instance_double(Net::HTTPOK, body: {records: payment_records}.to_json))
          allow(lago_client).to receive(:post_with_response)
            .with(hash_including(action_name: "create-payment"), headers)
            .and_return(instance_double(Net::HTTPOK, body: offset_response))
        end

        it "creates the memo, applies the offset to the original invoice, then records the link" do
          expect { service_call }.to change(IntegrationResource.where(syncable_type: "CreditNote"), :count).by(1)

          expect(lago_client).to have_received(:post_with_response).with(
            {
              action_name: "create-payment",
              input: {
                "CustomerRef" => {"value" => integration_customer.external_customer_id},
                "TotalAmt" => 0,
                "TxnDate" => credit_note.issuing_date.iso8601,
                "PrivateNote" => "Lago Credit Note Offset: #{credit_note.id}",
                "Line" => [
                  {"Amount" => 30, "LinkedTxn" => [{"TxnId" => "2383", "TxnType" => "Invoice"}]},
                  {"Amount" => 30, "LinkedTxn" => [{"TxnId" => "2376", "TxnType" => "CreditMemo"}]}
                ]
              }
            },
            headers
          ).once
        end

        context "when the offset is already applied" do
          let(:payment_records) { [{"Id" => "2390", "PrivateNote" => "Lago Credit Note Offset: #{credit_note.id}"}] }

          it "records the link without applying it again" do
            expect { service_call }.to change(IntegrationResource.where(syncable_type: "CreditNote"), :count).by(1)

            expect(lago_client).not_to have_received(:post_with_response).with(hash_including(action_name: "create-payment"), anything)
          end
        end

        context "when create-payment returns no id" do
          let(:offset_response) { {}.to_json }

          it "sends offset_payment_id_missing and records no link, so a retry applies it" do
            expect { service_call }.not_to change(IntegrationResource.where(syncable_type: "CreditNote"), :count)

            expect_error_webhook("offset_payment_id_missing", "QuickBooks returned no offset payment id")
          end
        end

        context "when the original invoice is not in QuickBooks" do
          let(:invoice_resource) { nil }

          it "raises invoice_missing so the job retries it once the invoice is synced, and creates nothing" do
            expect { service_call }.to raise_error(Integrations::Aggregator::BasePayload::Failure) { |error| expect(error.code).to eq("invoice_missing") }

            expect(IntegrationResource.where(syncable_type: "CreditNote")).to be_empty
            expect_not_created
          end
        end

        context "when the credit memo already exists but its offset is not applied" do
          let(:records) { [{"Id" => "2401", "PrivateNote" => "Lago Credit Note: #{credit_note.id}"}] }

          it "applies the offset from the existing memo and records the link" do
            expect { service_call }.to change(IntegrationResource.where(syncable_type: "CreditNote"), :count).by(1)

            expect_not_created
            expect(lago_client).to have_received(:post_with_response).with(
              hash_including(
                action_name: "create-payment",
                input: hash_including("Line" => include({"Amount" => 30, "LinkedTxn" => [{"TxnId" => "2401", "TxnType" => "CreditMemo"}]}))
              ),
              headers
            ).once
            expect(IntegrationResource.find_by(syncable_id: credit_note.id).external_id).to eq("2401")
          end
        end

        context "when the customer has another payment that day" do
          let(:payment_records) { [{"Id" => "77", "PrivateNote" => "Lago Payment: another"}] }

          it "still applies the offset" do
            expect { service_call }.to change(IntegrationResource.where(syncable_type: "CreditNote"), :count).by(1)

            expect(lago_client).to have_received(:post_with_response).with(hash_including(action_name: "create-payment"), headers).once
          end
        end

        context "when the offset payment lookup returns no records" do
          before do
            allow(lago_client).to receive(:post_with_response)
              .with(hash_including(action_name: "query-entities", input: {query: payment_query}), headers)
              .and_return(instance_double(Net::HTTPOK, body: {}.to_json))
          end

          it "raises offset_lookup_failed so the job retries it, without applying or linking" do
            expect { service_call }.to raise_error(Integrations::Aggregator::BasePayload::Failure) { |error| expect(error.code).to eq("offset_lookup_failed") }

            expect(lago_client).not_to have_received(:post_with_response).with(hash_including(action_name: "create-payment"), anything)
            expect(IntegrationResource.where(syncable_type: "CreditNote")).to be_empty
          end
        end

        context "when QuickBooks refuses the offset payment" do
          before do
            fault = {error: {payload: {Fault: {Error: [{Message: "Invalid Reference Id", Detail: "Invoice is closed"}], type: "ValidationFault"}}}}
            allow(lago_client).to receive(:post_with_response)
              .with(hash_including(action_name: "create-payment"), headers)
              .and_raise(LagoHttpClient::HttpError.new(400, fault.to_json, nil))
          end

          it "sends QuickBooks' message and records no link" do
            expect { service_call }.not_to change(IntegrationResource.where(syncable_type: "CreditNote"), :count)

            expect_error_webhook("Validation error", "Invalid Reference Id: Invoice is closed")
          end
        end

        context "when the offset payment hits a server error" do
          before do
            allow(lago_client).to receive(:post_with_response)
              .with(hash_including(action_name: "create-payment"), headers)
              .and_raise(LagoHttpClient::HttpError.new(500, {error: {message: "boom"}}.to_json, nil))
          end

          it "raises for the job retry and records no link" do
            expect { service_call }.to raise_error(LagoHttpClient::HttpError)

            expect(IntegrationResource.where(syncable_type: "CreditNote")).to be_empty
          end
        end
      end

      context "with a refund" do
        let(:integration_collection_mapping3) do
          create(:quickbooks_collection_mapping, integration:, mapping_type: :account, settings: {external_id: "35"})
        end
        let(:receipt_query) { "SELECT Id, PrivateNote FROM RefundReceipt WHERE DocNumber = 'LAGO-0001-CN001'" }
        let(:receipt_records) { [] }

        before do
          allow(lago_client).to receive(:post_with_response)
            .with(hash_including(action_name: "query-entities", input: {query: receipt_query}), headers)
            .and_return(instance_double(Net::HTTPOK, body: {records: receipt_records}.to_json))
          allow(lago_client).to receive(:post_with_response)
            .with(hash_including(action_name: "quickbooks-create-refund-receipt"), headers)
            .and_return(instance_double(Net::HTTPOK, body: File.read(Rails.root.join("spec/fixtures/integration_aggregator/credit_notes/quickbooks_create_refund_receipt_response.json"))))
        end

        def resources
          IntegrationResource.where(syncable_id: credit_note.id).pluck(:resource_type, :external_id)
        end

        context "when it is all refunded" do
          before { credit_note.update!(credit_amount_cents: 0, refund_amount_cents: 10_000, balance_amount_cents: 0) }

          def expect_receipt_refused(code, message)
            expect { service_call }.not_to change(IntegrationResource, :count)

            expect_error_webhook(code, message)
          end

          context "when another QuickBooks refund receipt holds the number" do
            let(:receipt_records) { [{"Id" => "99", "PrivateNote" => "Imported"}] }

            it "sends number_conflict and creates nothing" do
              expect_receipt_refused("number_conflict", "Another QuickBooks refund receipt already holds the number LAGO-0001-CN001")
              expect(lago_client).not_to have_received(:post_with_response).with(hash_including(action_name: "quickbooks-create-refund-receipt"), anything)
            end
          end

          context "when the refund receipt lookup returns no records" do
            before do
              allow(lago_client).to receive(:post_with_response)
                .with(hash_including(action_name: "query-entities", input: {query: receipt_query}), headers)
                .and_return(instance_double(Net::HTTPOK, body: {}.to_json))
            end

            it "sends refund_receipt_lookup_failed and creates nothing" do
              expect_receipt_refused("refund_receipt_lookup_failed", "QuickBooks refund receipt lookup failed")
              expect(lago_client).not_to have_received(:post_with_response).with(hash_including(action_name: "quickbooks-create-refund-receipt"), anything)
            end
          end

          context "when quickbooks-create-refund-receipt returns no id" do
            before do
              allow(lago_client).to receive(:post_with_response)
                .with(hash_including(action_name: "quickbooks-create-refund-receipt"), headers)
                .and_return(instance_double(Net::HTTPOK, body: {}.to_json))
            end

            it "sends refund_receipt_id_missing without a link" do
              expect_receipt_refused("refund_receipt_id_missing", "QuickBooks returned no refund receipt id")
            end
          end

          context "with a refund account mapping and no deposit account" do
            let(:integration_collection_mapping3) do
              create(:quickbooks_collection_mapping, integration:, mapping_type: :refund_account, settings: {external_id: "36"})
            end

            it "books the refund receipt from the refund account" do
              expect(service_call.external_id).to eq("2388")

              expect(lago_client).to have_received(:post_with_response).with(
                hash_including(action_name: "quickbooks-create-refund-receipt", input: hash_including("depositToAccountRef" => {"value" => "36"})),
                headers
              )
              expect(resources).to eq([["refund_receipt", "2388"]])
            end
          end

          it "books one refund receipt from the account mapping and no credit memo" do
            expect(service_call.external_id).to eq("2388")

            expect(lago_client).to have_received(:post_with_response).with(
              hash_including(
                action_name: "quickbooks-create-refund-receipt",
                input: hash_including(
                  "privateNote" => "Lago Credit Note Refund: #{credit_note.id}",
                  "requestId" => "#{credit_note.id}-refund",
                  "depositToAccountRef" => {"value" => "35"}
                )
              ),
              headers
            )
            expect_not_created
            expect(resources).to eq([["refund_receipt", "2388"]])
          end
        end

        context "when it is split between a credit and a refund" do
          before { credit_note.update!(credit_amount_cents: 6_000, refund_amount_cents: 4_000, balance_amount_cents: 6_000) }

          context "when an invoice in QuickBooks already used a credit of the credit note" do
            before do
              later_invoice = create(:invoice, customer:, organization:)
              create(:credit_note_credit, invoice: later_invoice, credit_note:, organization:)
              create(:integration_resource, integration:, syncable: later_invoice, resource_type: :invoice)
            end

            it "skips the credit memo but still books the refund receipt" do
              service_call

              expect_error_webhook(
                "credit_already_used", "A credit of this credit note is already on the Credit notes line of a QuickBooks invoice"
              )
              expect_not_created
              expect(resources).to eq([["refund_receipt", "2388"]])
            end
          end

          it "books the credit memo and the refund receipt, each linked" do
            expect(service_call.external_id).to eq("2376")

            expect(lago_client).to have_received(:post_with_response)
              .with(hash_including(action_name: "quickbooks-create-credit-memo", input: hash_including("line" => [hash_including("amount" => 60)])), headers)
            expect(lago_client).to have_received(:post_with_response)
              .with(hash_including(action_name: "quickbooks-create-refund-receipt", input: hash_including("line" => [hash_including("amount" => 40)])), headers)
            expect(resources).to contain_exactly(["credit_note", "2376"], ["refund_receipt", "2388"])
          end

          context "when another QuickBooks credit memo holds the number" do
            let(:records) { [{"Id" => "99", "PrivateNote" => "Imported"}] }

            it "stops before the refund receipt" do
              expect { service_call }.not_to change(IntegrationResource, :count)

              expect_error_webhook("number_conflict", "Another QuickBooks credit memo already holds the number LAGO-0001-CN001")
              expect(lago_client).not_to have_received(:post_with_response).with(hash_including(action_name: "quickbooks-create-refund-receipt"), anything)
            end
          end

          context "without a refund or deposit account mapping" do
            let(:integration_collection_mapping3) { nil }

            it "sends refund_account_missing before any call" do
              service_call

              expect_error_webhook("refund_account_missing", "Refund account missing")
              expect(lago_client).not_to have_received(:post_with_response)
            end
          end

          context "when both documents are already linked" do
            before do
              create(:integration_resource, integration:, syncable: credit_note, resource_type: :credit_note, external_id: "2376")
              create(:integration_resource, integration:, syncable: credit_note, resource_type: :refund_receipt, external_id: "2388")
            end

            it "sends nothing" do
              service_call

              expect(lago_client).not_to have_received(:post_with_response)
            end
          end

          context "when the credit memo is already linked" do
            before do
              create(:integration_resource, integration:, syncable: credit_note, resource_type: :credit_note, external_id: "2376")
            end

            it "books only the refund receipt" do
              service_call

              expect_not_created
              expect(resources).to contain_exactly(["credit_note", "2376"], ["refund_receipt", "2388"])
            end
          end
        end

        context "when the refund receipt of this credit note exists" do
          let(:receipt_records) { [{"Id" => "2388", "PrivateNote" => "Lago Credit Note Refund: #{credit_note.id}"}] }

          before { credit_note.update!(credit_amount_cents: 0, refund_amount_cents: 10_000, balance_amount_cents: 0) }

          it "links it without creating another" do
            service_call

            expect(lago_client).not_to have_received(:post_with_response)
              .with(hash_including(action_name: "quickbooks-create-refund-receipt"), anything)
            expect(resources).to eq([["refund_receipt", "2388"]])
          end
        end
      end

      context "without a tax mapping" do
        let(:integration_collection_mapping1) { nil }

        it "sends invalid_mapping and calls nothing" do
          service_call

          expect_error_webhook("invalid_mapping", "Invalid mapping")
          expect(lago_client).not_to have_received(:post_with_response)
        end
      end
    end
  end
end
