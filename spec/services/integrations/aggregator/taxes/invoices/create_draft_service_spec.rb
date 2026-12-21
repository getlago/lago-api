# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::Taxes::Invoices::CreateDraftService do
  subject(:service_call) { described_class.call(invoice:) }

  let(:integration) { create(:anrok_integration, organization:) }
  let(:customer) { create(:customer, :with_shipping_address, organization:) }
  let(:endpoint) { nango_action_endpoint }
  let(:action_name) { "anrok-create-ephemeral-transaction" }
  let(:current_time) { Time.current }
  let(:integration_collection_mapping1) do
    create(
      :netsuite_collection_mapping,
      integration:,
      mapping_type: :fallback_item,
      settings: {external_id: "1", external_account_code: "11", external_name: ""}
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
  let(:invoice) do
    create(
      :invoice,
      customer:,
      organization:
    )
  end
  let(:fee_add_on) do
    create(
      :fee,
      invoice:,
      add_on:,
      created_at: current_time - 3.seconds
    )
  end
  let(:fee_add_on_two) do
    create(
      :fee,
      invoice:,
      add_on: add_on_two,
      created_at: current_time - 2.seconds
    )
  end
  let(:headers) do
    {
      "Connection-Id" => integration.connection_id,
      "Authorization" => "Bearer #{ENV["NANGO_SECRET_KEY"]}",
      "Provider-Config-Key" => "anrok"
    }
  end
  let(:response_status) { 200 }
  let(:params) do
    [
      {
        "issuing_date" => invoice.issuing_date,
        "currency" => invoice.currency,
        "contact" => {
          "external_id" => integration_customer.external_customer_id,
          "name" => customer.name,
          "address_line_1" => customer.shipping_address_line1,
          "city" => customer.shipping_city,
          "zip" => customer.shipping_zipcode,
          "country" => customer.shipping_country,
          "taxable" => false,
          "tax_number" => nil
        },
        "fees" => [
          {
            "item_key" => fee_add_on.item_key,
            "item_id" => fee_add_on.id,
            "item_code" => "m1",
            "amount_cents" => 200
          },
          {
            "item_key" => fee_add_on_two.item_key,
            "item_id" => fee_add_on_two.id,
            "item_code" => "1",
            "amount_cents" => 200
          }
        ],
        "tax_date" => invoice.issuing_date
      }
    ]
  end
  let(:integration_customer) { create(:anrok_customer, integration:, customer:) }

  let_it_be(:organization) { create_default(:organization) }

  before_all do
    create_default(:plan)
  end

  let_it_be(:add_on) { create(:add_on, organization:) }
  let_it_be(:add_on_two) { create(:add_on, organization:) }

  before do
    integration_customer
    integration_collection_mapping1
    integration_mapping_add_on
    fee_add_on
    fee_add_on_two

    stub_request(:post, endpoint).with(body: {action_name:, input: params}.to_json, headers:)
      .and_return(status: response_status, body:)
  end

  describe "#call" do
    context "when service call is successful" do
      context "when taxes are successfully fetched" do
        let(:base_body) do
          path = Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/success_response.json")
          File.read(path)
        end
        let(:body) { base_body }

        it "returns fees" do
          result = service_call

          expect(result).to be_success
          expect(result.fees.first.tax_breakdown.first.rate).to eq("0.10")
          expect(result.fees.first.tax_breakdown.first.name).to eq("GST/HST")
          expect(result.fees.first.tax_breakdown.last.name).to eq("Reverse charge")
          expect(result.fees.first.tax_breakdown.last.type).to eq("exempt")
          expect(result.fees.first.tax_breakdown.last.rate).to eq("0.00")
        end

        context "when a fee has no amount" do
          let(:fee_add_on_two) do
            create(
              :fee,
              invoice:,
              add_on: add_on_two,
              amount_cents: 0,
              created_at: current_time - 2.seconds
            )
          end
          let(:params) { super().tap { |request_body| request_body.first["fees"] = [request_body.first["fees"].first] } }

          it "excludes it from the request" do
            service_call

            expect(WebMock).to have_requested(:post, endpoint).with(body: {action_name:, input: params}.to_json)
          end
        end

        context "when no fee has an amount" do
          let(:fee_add_on) do
            create(
              :fee,
              invoice:,
              add_on:,
              amount_cents: 0,
              created_at: current_time - 3.seconds
            )
          end
          let(:fee_add_on_two) do
            create(
              :fee,
              invoice:,
              add_on: add_on_two,
              amount_cents: 0,
              created_at: current_time - 2.seconds
            )
          end

          let(:params) { super().tap { |body| body.first["fees"] = [body.first["fees"].first.merge("amount_cents" => 0)] } }

          it "still reports the invoice, standing it on a single fee" do
            service_call

            expect(WebMock).to have_requested(:post, endpoint).with(body: {action_name:, input: params}.to_json)
          end
        end

        context "when special rules applied" do
          let(:body) do
            parsed_body = JSON.parse(base_body)
            parsed_body["succeededInvoices"].first["fees"].first["tax_amount_cents"] = 0
            parsed_body["succeededInvoices"].first["fees"].first["tax_breakdown"] = [
              {
                reason: "",
                type: rule
              }
            ]
            parsed_body.to_json
          end

          special_rules =
            [
              {received_type: "notCollecting", expected_name: "Not collecting"},
              {received_type: "productNotTaxed", expected_name: "Product not taxed"},
              {received_type: "jurisNotTaxed", expected_name: "Juris not taxed"},
              {received_type: "jurisHasNoTax", expected_name: "Juris has no tax"},
              {received_type: "specialUnknownRule", expected_name: "Special unknown rule"}
            ]

          special_rules.each do |specific_rule|
            context "when applied rule is #{specific_rule}" do
              let(:rule) { specific_rule[:received_type] }

              it "returns fee object with populated for the specific rule fields" do
                result = service_call

                expect(result).to be_success
                expect(result.fees.first.tax_breakdown.last.name).to eq(specific_rule[:expected_name])
                expect(result.fees.first.tax_breakdown.last.type).to eq(specific_rule[:received_type])
                expect(result.fees.first.tax_breakdown.last.rate).to eq("0.00")
                expect(result.fees.first.tax_breakdown.last.tax_amount).to eq(0)
              end
            end
          end
        end

        context "when taxes are paid by seller" do
          let(:body) do
            path = Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/success_response_seller_pays_taxes.json")
            File.read(path)
          end

          it "returns fee object with empty tax breakdown" do
            result = service_call

            expect(result).to be_success
            expect(result.fees.first.tax_breakdown.last.name).to eq("Tax")
            expect(result.fees.first.tax_breakdown.last.type).to eq("tax")
            expect(result.fees.first.tax_breakdown.last.rate).to eq("0.00")
            expect(result.fees.first.tax_breakdown.last.tax_amount).to eq(0)
          end
        end

        context "when taxes are rounded down to zero" do
          let(:body) do
            parsed_body = JSON.parse(base_body)
            parsed_body["succeededInvoices"].first["fees"].first["tax_amount_cents"] = 0
            parsed_body["succeededInvoices"].first["fees"].first["tax_breakdown"].first["tax_amount"] = 0.422
            parsed_body.to_json
          end

          it "preserves the provider tax breakdown" do
            result = service_call

            expect(result).to be_success
            expect(result.fees.first.tax_breakdown.first).to have_attributes(
              name: "GST/HST",
              type: "tax_exempt",
              rate: "0.10",
              tax_amount: 0.422
            )
          end
        end

        context "with the draft taxes cache" do
          before { allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new) }

          it "asks Anrok once for identical requests" do
            described_class.call(invoice:)
            result = service_call

            expect(result).to be_success
            expect(result.fees.first.tax_breakdown.first.name).to eq("GST/HST")
            expect(WebMock).to have_requested(:post, endpoint).once
          end
        end

        context "with reused tax rates" do
          subject(:service_call) { described_class.call(invoice:, reuse_tax_rates:) }

          let(:reuse_tax_rates) { true }
          let(:counter) { Yabeda.tax_providers.draft_tax_rates_cache_total }
          let(:body) do
            {
              "succeededInvoices" => [
                {
                  "fees" => [
                    {"item_id" => fee_add_on.id, "item_code" => "m1", "amount_cents" => 200, "tax_amount_cents" => 20, "tax_breakdown" => [{"name" => "GST/HST", "rate" => "0.10", "tax_amount" => 20, "type" => "tax"}]},
                    {"item_id" => fee_add_on_two.id, "item_code" => "1", "amount_cents" => 200, "tax_amount_cents" => 30, "tax_breakdown" => [{"name" => "GST/HST", "rate" => "0.15", "tax_amount" => 30, "type" => "tax"}]}
                  ]
                }
              ],
              "failedInvoices" => []
            }.to_json
          end

          before do
            allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
            allow(counter).to receive(:increment)

            described_class.call(invoice:, reuse_tax_rates: true)

            # Usage grew since the first answer, within the same amount band
            fee_add_on.update!(amount_cents: 400, precise_amount_cents: 400)
            fee_add_on_two.update!(amount_cents: 300, precise_amount_cents: 300)
            invoice.fees.reload
          end

          it "prices the new amounts with the rates of the first answer" do
            result = service_call

            expect(result).to be_success
            expect(result.fees.map { [it.item_id, it.amount_cents, it.tax_amount_cents] }).to eq(
              [
                [fee_add_on.id, 400, 40], # 400 * 20 / 200
                [fee_add_on_two.id, 300, 45] # 300 * 30 / 200
              ]
            )
            expect(WebMock).to have_requested(:post, endpoint).once
            expect(counter).to have_received(:increment).with({provider: "anrok", outcome: :miss}).once
            expect(counter).to have_received(:increment).with({provider: "anrok", outcome: :hit}).once
          end

          context "when the amounts did not change" do
            before do
              fee_add_on.update!(amount_cents: 200, precise_amount_cents: 200.0000000001)
              fee_add_on_two.update!(amount_cents: 200, precise_amount_cents: 200.0000000001)
              invoice.fees.reload
            end

            it "prefers the exact answer to an estimate" do
              result = service_call

              expect(result.fees.map(&:tax_amount_cents)).to eq([20, 30])
              expect(WebMock).to have_requested(:post, endpoint).once
              expect(counter).to have_received(:increment).with({provider: "anrok", outcome: :exact}).once
              expect(counter).not_to have_received(:increment).with({provider: "anrok", outcome: :hit})
            end
          end

          context "when a fee is negative" do
            before do
              stub_request(:post, endpoint).and_return(status: 200, body:)
              fee_add_on_two.update!(amount_cents: -100, precise_amount_cents: -100)
              invoice.fees.reload
            end

            it "asks the provider and counts the request as skipped" do
              service_call

              expect(WebMock).to have_requested(:post, endpoint).twice
              expect(counter).to have_received(:increment).with({provider: "anrok", outcome: :skipped}).once
            end
          end

          context "when the rates cache is turned off" do
            before do
              stub_request(:post, endpoint).and_return(status: 200, body:)
              stub_const("ENV", ENV.to_h.merge("LAGO_DRAFT_TAX_RATES_CACHE_TTL_SECONDS" => "0"))
            end

            it "asks the provider" do
              service_call

              expect(WebMock).to have_requested(:post, endpoint).twice
              expect(counter).to have_received(:increment).once # the first call only
            end
          end

          context "when the exact cache answered the first request" do
            before do
              stub_request(:post, endpoint).and_return(status: 200, body:)

              Rails.cache.clear
              fee_add_on.update!(amount_cents: 200, precise_amount_cents: 200)
              fee_add_on_two.update!(amount_cents: 200, precise_amount_cents: 200)
              invoice.fees.reload

              # Fills the exact cache only, then answers the same request from it
              described_class.call(invoice:)
              described_class.call(invoice:, reuse_tax_rates: true)

              fee_add_on.update!(amount_cents: 400, precise_amount_cents: 400)
              fee_add_on_two.update!(amount_cents: 300, precise_amount_cents: 300)
              invoice.fees.reload
            end

            it "does not keep its rates" do
              service_call

              # first call of the outer context, the exact-cache fill, then this one
              expect(WebMock).to have_requested(:post, endpoint).times(3)
            end
          end

          context "when the caller needs the exact taxes" do
            let(:reuse_tax_rates) { false }

            before { stub_request(:post, endpoint).and_return(status: 200, body:) }

            it "asks the provider" do
              service_call

              expect(WebMock).to have_requested(:post, endpoint).twice
            end
          end
        end
      end

      context "when taxes are not successfully fetched" do
        let(:body) do
          path = Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/failure_response.json")
          File.read(path)
        end

        it "does not return fees" do
          result = service_call

          expect(result).not_to be_success
          expect(result.fees).to be(nil)
          expect(result.error).to be_a(BaseService::ServiceFailure)
          expect(result.error.code).to eq("taxDateTooFarInFuture")
        end

        it "delivers an error webhook" do
          expect { service_call }.to enqueue_job(SendWebhookJob)
            .with(
              "customer.tax_provider_error",
              customer,
              provider: "anrok",
              provider_code: integration.code,
              provider_error: {
                message: "Service failure",
                error_code: "taxDateTooFarInFuture"
              }
            )
        end

        context "when the invoice is a credit purchase" do
          let(:invoice) { create(:invoice, :credit_purchase, :open, customer:, organization:) }

          it "returns the error without a webhook" do
            result = nil
            expect { result = service_call }.not_to have_enqueued_job(SendWebhookJob)

            expect(result.error.code).to eq("taxDateTooFarInFuture")
          end
        end

        context "with the draft taxes cache" do
          before { allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new) }

          it "asks Anrok again on the next call" do
            described_class.call(invoice:)
            service_call

            expect(WebMock).to have_requested(:post, endpoint).twice
          end
        end

        context "when no integration mapping is defined" do
          let(:integration_collection_mapping1) { nil }
          let(:integration_mapping_add_on) { nil }
          let(:body) do
            path = Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/failure_response.json")
            body_string = File.read(path)
            body = JSON.parse(body_string)
            body["failedInvoices"].first["validation_errors"] = "Request body: \"lineItems\": 0: \"productExternalId\": String must contain at least 1 character(s)."
            body.to_json
          end

          before do
            params.first["fees"].each { |fee| fee["item_code"] = nil }
            stub_request(:post, endpoint).with(body: {action_name:, input: params}.to_json, headers:)
              .and_return(status: response_status, body:)
          end

          it "sends request to anrok with empty link to fallback item" do
            result = service_call

            expect(result).not_to be_success
            expect(result.fees).to be(nil)
            expect(result.error).to be_a(BaseService::ServiceFailure)
            expect(result.error.code).to eq("validationError")
          end
        end

        context "when the body contains a bad gateway error" do
          let(:body) do
            path = Rails.root.join("spec/fixtures/integration_aggregator/bad_gateway_error.html")
            File.read(path)
          end

          it "raises an HTTP error" do
            expect { service_call }.to raise_error(Integrations::Aggregator::BadGatewayError)
          end
        end

        context "when it is an out of memory error" do
          let(:body) do
            {"succeededInvoices" => [], "failedInvoices" => [{"validation_errors" => "function_runtime_out_of_memory"}]}.to_json
          end

          it "raises OutOfMemoryError" do
            expect { service_call }.to raise_error(Integrations::Aggregator::OutOfMemoryError)
          end
        end

        context "when it is a server contention error" do
          let(:body) do
            {"succeededInvoices" => [], "failedInvoices" => [{"validation_errors" => "API limit exceeded"}]}.to_json
          end

          it "raises ServerContentionError" do
            expect { service_call }.to raise_error(Integrations::Aggregator::ServerContentionError)
          end
        end
      end
    end

    context "when service call is not successful" do
      let(:body) do
        path = Rails.root.join("spec/fixtures/integration_aggregator/error_response.json")
        File.read(path)
      end

      context "when the body contains a bad gateway error" do
        let(:response_status) { 200 }
        let(:body) do
          path = Rails.root.join("spec/fixtures/integration_aggregator/bad_gateway_error.html")
          File.read(path)
        end

        it "raises an HTTP error" do
          expect { service_call }.to raise_error(Integrations::Aggregator::BadGatewayError)
        end
      end

      context "when the error code is 502" do
        let(:response_status) { 502 }
        let(:body) { "" }

        it "raises an HTTP error" do
          expect { service_call }.to raise_error(Integrations::Aggregator::BadGatewayError)
        end
      end

      context "when it is a script error" do
        let(:response_status) { 501 }
        let(:body) do
          path = Rails.root.join("spec/fixtures/integration_aggregator/error_script_response.json")
          File.read(path)
        end

        it "returns an error" do
          result = service_call

          expect(result).not_to be_success
          expect(result.fees).to be(nil)
          expect(result.error).to be_a(BaseService::ServiceFailure)
          expect(result.error.code).to eq("action_script_failure")
        end

        it "delivers no error webhook" do
          expect { service_call }.not_to have_enqueued_job(SendWebhookJob)
        end

        context "when the invoice is a credit purchase" do
          let(:invoice) { create(:invoice, :credit_purchase, :open, customer:, organization:) }

          it "returns the error without a webhook" do
            result = nil
            expect { result = service_call }.not_to have_enqueued_job(SendWebhookJob)

            expect(result.error.code).to eq("action_script_failure")
          end
        end
      end

      context "when it is another server error" do
        let(:response_status) { 501 }

        it "returns an error" do
          result = service_call

          expect(result).not_to be_success
          expect(result.fees).to be(nil)
          expect(result.error).to be_a(BaseService::ServiceFailure)
          expect(result.error.code).to eq("action_script_runtime_error")
        end
      end

      context "when it is a request limit error" do
        let(:response_status) { 429 }
        let(:body) { {error: {code: "SSS_REQUEST_LIMIT_EXCEEDED"}}.to_json }

        it "raises RequestLimitError" do
          expect { service_call }.to raise_error(Integrations::Aggregator::RequestLimitError)
        end
      end

      context "when it is a task in progress error" do
        let(:response_status) { 500 }
        let(:body) { {error: {code: "action_script_failure", message: "Task abc12345-1234-1234-1234-abc123456789 is in progress"}}.to_json }

        it "raises TaskInProgressError" do
          expect { service_call }.to raise_error(Integrations::Aggregator::TaskInProgressError)
        end
      end

      context "when it is a task expired error" do
        let(:response_status) { 500 }
        let(:body) { {error: {code: "action_script_failure", message: "Task abc12345-1234-1234-1234-abc123456789 expired"}}.to_json }

        it "raises TaskExpiredError" do
          expect { service_call }.to raise_error(Integrations::Aggregator::TaskExpiredError)
        end
      end

      context "when it is an orchestrator failure error" do
        let(:response_status) { 500 }
        let(:body) { {error: {code: "action_script_failure", message: "POST http://nango-orchestrator-svc.nango/v1/immediate failed"}}.to_json }

        it "raises OrchestratorFailureError" do
          expect { service_call }.to raise_error(Integrations::Aggregator::OrchestratorFailureError)
        end
      end

      context "when the error code is 500 with a server_error body" do
        let(:response_status) { 500 }
        let(:body) { {error: {code: "server_error"}}.to_json }

        it "raises ServerError" do
          expect { service_call }.to raise_error(Integrations::Aggregator::ServerError, /\A500: /)
        end
      end

      context "when the error code is 503 with an empty body" do
        let(:response_status) { 503 }
        let(:body) { "" }

        it "raises ServerError" do
          expect { service_call }.to raise_error(Integrations::Aggregator::ServerError, /\A503: /)
        end
      end

      context "when the error code is 504" do
        let(:response_status) { 504 }

        it "raises ServerError" do
          expect { service_call }.to raise_error(Integrations::Aggregator::ServerError, /\A504: /)
        end
      end

      context "when the error code is 4xx" do
        let(:response_status) { 400 }

        it "returns a service failure" do
          result = service_call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ServiceFailure)
          expect(result.error.code).to eq("action_script_runtime_error")
        end
      end

      context "when a network timeout occurs" do
        before { stub_request(:post, endpoint).to_raise(Net::ReadTimeout) }

        it "raises TimeoutError" do
          expect { service_call }.to raise_error(Integrations::Aggregator::TimeoutError)
        end
      end
    end

    context "when the customer is linked to Fonoa" do
      let(:integration) { create(:fonoa_integration, organization:) }
      let(:integration_customer) { create(:fonoa_customer, integration:, customer:) }
      let(:headers) { {} } # Fonoa is not called through Nango
      let(:response_status) { 200 }
      let(:body) { "" }
      let(:taxes_result) { BaseService::Result.new }

      before { allow(Integrations::Fonoa::Taxes::CalculateService).to receive(:call).and_return(taxes_result) }

      context "without allow_fonoa" do
        it "does not call Fonoa" do
          expect { service_call }.to raise_error(NotImplementedError)
          expect(Integrations::Fonoa::Taxes::CalculateService).not_to have_received(:call)
        end
      end

      context "with allow_fonoa" do
        subject(:service_call) { described_class.call(invoice:, allow_fonoa: true) }

        it "returns the Fonoa calculation of a draft" do
          expect(service_call).to eq(taxes_result)
          expect(Integrations::Fonoa::Taxes::CalculateService).to have_received(:call)
            .with(invoice:, fees: a_collection_containing_exactly(fee_add_on, fee_add_on_two), finalized: false)
        end

        context "when Fonoa refuses the invoice" do
          let(:taxes_result) { BaseService::Result.new.tap { it.service_failure!(code: "validation", message: "bad") } }

          it "sends the provider error webhook" do
            expect(service_call).not_to be_success
            expect(SendWebhookJob).to have_been_enqueued
              .with("customer.tax_provider_error", customer, hash_including(provider: "fonoa", provider_error: hash_including(error_code: "validation")))
          end

          context "with a credit purchase invoice" do
            let(:invoice) { create(:invoice, :credit_purchase, customer:, organization:) }

            it "sends no webhook" do
              service_call

              expect(SendWebhookJob).not_to have_been_enqueued.with("customer.tax_provider_error", any_args)
            end
          end
        end
      end
    end
  end

  describe "Nango action" do
    context "with an Avalara integration" do
      let(:integration) { create(:avalara_integration, organization:) }
      let(:integration_customer) { create(:avalara_customer, integration:, customer:) }
      let(:body) { File.read(Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/success_response.json")) }

      before do
        stub_request(:post, endpoint)
          .with(body: hash_including(action_name: "request-tax-draft-invoice"))
          .and_return(status: 200, body:)
      end

      it "triggers the request-tax-draft-invoice action" do
        expect(service_call).to be_success
        expect(WebMock).to have_requested(:post, endpoint)
          .with(body: hash_including(action_name: "request-tax-draft-invoice"))
      end
    end
  end
end
