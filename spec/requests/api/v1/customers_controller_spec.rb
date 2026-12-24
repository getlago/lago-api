# frozen_string_literal: true

require "rails_helper"

RSpec.describe Api::V1::CustomersController do
  describe "POST /api/v1/customers" do
    subject { post_with_token(organization, "/api/v1/customers", {customer: create_params}) }

    let(:organization) { stripe_provider.organization }
    let(:stripe_provider) { create(:stripe_provider) }
    let(:create_params) do
      {
        external_id: SecureRandom.uuid,
        name: "Foo Bar Inc.",
        firstname: "Foo",
        lastname: "Bar",
        customer_type: "company",
        currency: "EUR",
        timezone: "America/New_York",
        external_salesforce_id: "foobar"
      }
    end

    include_examples "requires API permission", "customer", "write"

    context "when net_payment_term is larger than an integer" do
      let(:create_params) { {external_id: SecureRandom.uuid, currency: "EUR", net_payment_term: 10**12} }

      it "returns a validation error instead of a 500" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:error_details]).to eq({net_payment_term: ["value_is_out_of_range"]})
      end
    end

    context "with a structured payment_term" do
      before { create_params[:payment_term] = {term_type: "day_of_month", day_of_month: 15, month_offset: 2} }

      it "writes the term and returns it with a null alias" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:customer][:payment_term]).to eq(term_type: "day_of_month", day_of_month: 15, month_offset: 2)
        expect(json[:customer][:net_payment_term]).to be_nil
      end
    end

    context "with a payment_term conflicting with the net_payment_term sent alongside" do
      before { create_params.merge!(payment_term: {term_type: "net", days: 30}, net_payment_term: 60) }

      it "lets payment_term win" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:customer][:payment_term]).to eq(term_type: "net", days: 30)
        expect(json[:customer][:net_payment_term]).to eq(30)
      end
    end

    context "with a payment_term carrying an unexpected field" do
      before { create_params[:payment_term] = {term_type: "end_of_month", days: 3} }

      it "returns a validation error" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
        expect(json[:error_details][:payment_term]).to eq(["unexpected_fields"])
      end
    end

    context "with a payment_term whose days exceed 365" do
      before { create_params[:payment_term] = {term_type: "net_end_of_month", days: 10**12} }

      it "returns a validation error" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
        expect(json[:error_details][:payment_term]).to eq(["invalid_days"])
      end
    end

    context "with a payment_term sent as an array of objects" do
      before { create_params[:payment_term] = [{term_type: "net", days: 30}] }

      it "returns a validation error instead of raising" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
        expect(json[:error_details][:payment_term]).to eq(["invalid_format"])
      end
    end

    context "with a non-hash payment_term" do
      before { create_params[:payment_term] = "net 30" }

      it "returns a validation error instead of silently dropping the value" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
        expect(json[:error_details][:payment_term]).to eq(["invalid_format"])
      end
    end

    context "with a null payment_term" do
      let(:customer) do
        create(:customer, organization:, payment_term: {"term_type" => "net", "days" => 30}, net_payment_term: 30)
      end

      before { create_params.merge!(external_id: customer.external_id, payment_term: nil) }

      it "clears the term" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:customer][:payment_term]).to be_nil
        expect(json[:customer][:net_payment_term]).to be_nil
      end
    end

    context "with a null payment_term alongside a net_payment_term (alias matrix row 9)" do
      let(:customer) do
        create(:customer, organization:, payment_term: {"term_type" => "net", "days" => 30}, net_payment_term: 30)
      end

      before { create_params.merge!(external_id: customer.external_id, net_payment_term: 20, payment_term: nil) }

      it "lets the null payment_term win and clears both" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:customer][:payment_term]).to be_nil
        expect(json[:customer][:net_payment_term]).to be_nil
      end
    end

    context "with a net_payment_term as a digit string" do
      before { create_params.merge!(net_payment_term: "45") }

      it "casts it to an integer" do
        subject

        expect(response).to be_successful
        expect(json[:customer][:net_payment_term]).to eq(45)
        expect(json[:customer][:payment_term]).to eq(term_type: "net", days: 45)
      end
    end

    context "with a decimal net_payment_term" do
      before { create_params.merge!(net_payment_term: 30.5) }

      it "truncates it to an integer" do
        subject

        expect(response).to be_successful
        expect(json[:customer][:net_payment_term]).to eq(30)
        expect(json[:customer][:payment_term]).to eq(term_type: "net", days: 30)
      end
    end

    context "with a negative net_payment_term" do
      before { create_params.merge!(net_payment_term: -1) }

      it "fails with the legacy value_is_out_of_range code" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
        expect(json[:error_details][:net_payment_term]).to eq(["value_is_out_of_range"])
      end
    end

    context "with an object net_payment_term for an existing customer" do
      let(:customer) do
        create(:customer, organization:, currency: "EUR", net_payment_term: 30, payment_term: {"term_type" => "net", "days" => 30})
      end

      before { create_params.merge!(external_id: customer.external_id, net_payment_term: {days: 60}) }

      it "ignores it and keeps the term" do
        subject

        expect(response).to be_successful
        expect(customer.reload.net_payment_term).to eq(30)
        expect(customer.payment_term).to eq("term_type" => "net", "days" => 30)
      end
    end

    context "when firstname and lastname contain null bytes" do
      let(:create_params) do
        {
          external_id: SecureRandom.uuid,
          name: "Foo\u0000Bar",
          firstname: "\u0000",
          lastname: "\u0000",
          currency: "EUR"
        }
      end

      it "strips the null bytes instead of returning a 500" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:customer][:name]).to eq("FooBar")
        expect(json[:customer][:firstname]).to eq("")
        expect(json[:customer][:lastname]).to eq("")
      end
    end

    it "returns a success" do
      subject

      expect(response).to have_http_status(:success)

      expect(json[:customer][:lago_id]).to be_present
      expect(json[:customer][:external_id]).to eq(create_params[:external_id])
      expect(json[:customer][:name]).to eq(create_params[:name])
      expect(json[:customer][:firstname]).to eq(create_params[:firstname])
      expect(json[:customer][:lastname]).to eq(create_params[:lastname])
      expect(json[:customer][:customer_type]).to eq(create_params[:customer_type])
      expect(json[:customer][:created_at]).to be_present
      expect(json[:customer][:currency]).to eq(create_params[:currency])
      expect(json[:customer][:external_salesforce_id]).to eq(create_params[:external_salesforce_id])
      expect(json[:customer][:account_type]).to eq("customer")
      expect(json[:customer][:billing_entity_code]).to eq(organization.default_billing_entity.code)
    end

    context "with premium features", :premium do
      let(:create_params) do
        {
          external_id: SecureRandom.uuid,
          name: "Foo Bar",
          timezone: "America/New_York"
        }
      end

      it "returns a success" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:customer][:timezone]).to eq(create_params[:timezone])
      end
    end

    context "with finalize_zero_amount_invoice" do
      let(:create_params) do
        {
          external_id: SecureRandom.uuid,
          finalize_zero_amount_invoice: "skip"
        }
      end

      it "returns a success" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:customer][:finalize_zero_amount_invoice]).to eq("skip")
      end
    end

    context "with an x402 agent address" do
      let(:create_params) { {external_id: SecureRandom.uuid, x402_agent_address: "0xf4a43B9cc729c9E4E139CB86808f48e3eD09Dcb2"} }

      it "ignores the address" do
        subject

        expect(response).to have_http_status(:success)
        expect(organization.customers.find_by(external_id: create_params[:external_id]).x402_agent_address).to be_nil
      end

      it "omits the address from the response" do
        subject

        expect(json[:customer]).not_to have_key(:x402_agent_address)
      end

      context "when the customer is an agent" do
        let(:customer) { create(:customer, organization:, x402_agent_address: "0x94bA479439C2f1bA5f5DaCBD06Ea0c129604B4a5") }
        let(:create_params) { {external_id: customer.external_id, x402_agent_address: "0xf4a43B9cc729c9E4E139CB86808f48e3eD09Dcb2"} }

        before { customer }

        it "keeps the stored address" do
          subject

          expect(response).to have_http_status(:success)
          expect(customer.reload.x402_agent_address).to eq("0x94bA479439C2f1bA5f5DaCBD06Ea0c129604B4a5")
        end
      end
    end

    context "with billing configuration", :premium do
      let(:create_params) do
        {
          external_id: SecureRandom.uuid,
          name: "Foo Bar",
          billing_configuration: {
            invoice_grace_period: 3,
            subscription_invoice_issuing_date_anchor: "current_period_end",
            subscription_invoice_issuing_date_adjustment: "keep_anchor",
            payment_provider: "stripe",
            payment_provider_code: stripe_provider.code,
            provider_customer_id: "stripe_id",
            document_locale: "fr",
            provider_payment_methods:
          }
        }
      end

      before do
        stub_request(:post, "https://api.stripe.com/v1/checkout/sessions")
          .to_return(status: 200, body: body.to_json, headers: {})

        allow(::Stripe::Checkout::Session).to receive(:create)
          .and_return({"url" => "https://example.com"})

        subject
      end

      context "when provider payment methods are shared_payment_token" do
        let(:provider_payment_methods) { %w[shared_payment_token] }

        it "returns an unprocessable entity error" do
          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:error_details]).to eq({provider_payment_methods: ["value_is_invalid"]})
        end
      end

      context "when provider payment methods are not present" do
        let(:provider_payment_methods) { nil }

        it "returns a success" do
          expect(response).to have_http_status(:success)

          expect(json[:customer][:lago_id]).to be_present
          expect(json[:customer][:external_id]).to eq(create_params[:external_id])

          billing = json[:customer][:billing_configuration]

          expect(billing).to be_present
          expect(billing[:payment_provider]).to eq("stripe")
          expect(billing[:payment_provider_code]).to eq(stripe_provider.code)
          expect(billing[:provider_customer_id]).to eq("stripe_id")
          expect(billing[:invoice_grace_period]).to eq(3)
          expect(billing[:subscription_invoice_issuing_date_anchor]).to eq("current_period_end")
          expect(billing[:subscription_invoice_issuing_date_adjustment]).to eq("keep_anchor")
          expect(billing[:document_locale]).to eq("fr")
          expect(billing[:provider_payment_methods]).to eq(%w[card])
        end
      end

      context "when both provider payment methods are set" do
        let(:provider_payment_methods) { %w[card sepa_debit] }

        it "returns a success" do
          expect(response).to have_http_status(:success)

          expect(json[:customer][:lago_id]).to be_present
          expect(json[:customer][:external_id]).to eq(create_params[:external_id])

          billing = json[:customer][:billing_configuration]

          expect(billing).to be_present
          expect(billing[:payment_provider]).to eq("stripe")
          expect(billing[:payment_provider_code]).to eq(stripe_provider.code)
          expect(billing[:provider_customer_id]).to eq("stripe_id")
          expect(billing[:invoice_grace_period]).to eq(3)
          expect(billing[:subscription_invoice_issuing_date_anchor]).to eq("current_period_end")
          expect(billing[:subscription_invoice_issuing_date_adjustment]).to eq("keep_anchor")
          expect(billing[:document_locale]).to eq("fr")
          expect(billing[:provider_payment_methods]).to eq(%w[card sepa_debit])
        end
      end

      context "when provider payment methods contain only card" do
        let(:provider_payment_methods) { %w[card] }

        it "returns a success" do
          expect(response).to have_http_status(:success)

          expect(json[:customer][:lago_id]).to be_present
          expect(json[:customer][:external_id]).to eq(create_params[:external_id])

          billing = json[:customer][:billing_configuration]

          expect(billing).to be_present
          expect(billing[:payment_provider]).to eq("stripe")
          expect(billing[:payment_provider_code]).to eq(stripe_provider.code)
          expect(billing[:provider_customer_id]).to eq("stripe_id")
          expect(billing[:invoice_grace_period]).to eq(3)
          expect(billing[:subscription_invoice_issuing_date_anchor]).to eq("current_period_end")
          expect(billing[:subscription_invoice_issuing_date_adjustment]).to eq("keep_anchor")
          expect(billing[:document_locale]).to eq("fr")
          expect(billing[:provider_payment_methods]).to eq(%w[card])
        end
      end

      context "when provider payment methods contain only sepa_debit" do
        let(:provider_payment_methods) { %w[sepa_debit] }

        it "returns a success" do
          expect(response).to have_http_status(:success)

          expect(json[:customer][:lago_id]).to be_present
          expect(json[:customer][:external_id]).to eq(create_params[:external_id])

          billing = json[:customer][:billing_configuration]

          expect(billing).to be_present
          expect(billing[:payment_provider]).to eq("stripe")
          expect(billing[:payment_provider_code]).to eq(stripe_provider.code)
          expect(billing[:provider_customer_id]).to eq("stripe_id")
          expect(billing[:invoice_grace_period]).to eq(3)
          expect(billing[:subscription_invoice_issuing_date_anchor]).to eq("current_period_end")
          expect(billing[:subscription_invoice_issuing_date_adjustment]).to eq("keep_anchor")
          expect(billing[:document_locale]).to eq("fr")
          expect(billing[:provider_payment_methods]).to eq(%w[sepa_debit])
        end
      end
    end

    context "when updating a customer with a payment provider code that matches no connection" do
      let(:customer) do
        create(
          :customer,
          organization:,
          name: "Before",
          payment_provider: "stripe",
          payment_provider_code: stripe_provider.code
        )
      end
      let(:create_params) do
        {
          external_id: customer.external_id,
          name: "After",
          billing_configuration: {
            payment_provider: "stripe",
            payment_provider_code: "unknown_code",
            provider_customer_id: "cus_1"
          }
        }
      end

      before do
        create(:stripe_customer, customer:, payment_provider: stripe_provider, provider_customer_id: "cus_1")
      end

      it "returns a validation error and leaves the customer unchanged" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:code]).to eq("validation_errors")
        expect(json[:error_details]).to eq({base: ["payment_provider_not_found"]})

        customer.reload
        expect(customer.name).to eq("Before")
        expect(customer.payment_provider_code).to eq(stripe_provider.code)
      end
    end

    context "when the provider refuses a synchronous sync" do
      let(:create_params) do
        {
          external_id: SecureRandom.uuid,
          name: "Foo Bar",
          billing_configuration: {payment_provider:, payment_provider_code: provider.code, sync_with_provider: true, sync: true}
        }
      end

      context "with Adyen" do
        let(:payment_provider) { "adyen" }
        let(:provider) { create(:adyen_provider, organization:) }
        let(:adyen_client) { instance_double(Adyen::Client) }
        let(:checkout) { Adyen::Checkout.new(adyen_client, 70) }
        let(:payment_links_api) { Adyen::PaymentLinksApi.new(adyen_client, 70) }

        before do
          allow(Adyen::Client).to receive(:new).and_return(adyen_client)
          allow(adyen_client).to receive(:checkout).and_return(checkout)
          allow(checkout).to receive(:payment_links_api).and_return(payment_links_api)
          allow(payment_links_api).to receive(:payment_links).and_return(generate(:adyen_payment_links_error_response))
        end

        it "returns a validation error on the provider's code" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(status: 422, error: "Unprocessable Entity", code: "validation_errors", error_details: {base: ["validation"]})
        end
      end

      context "with GoCardless" do
        let(:payment_provider) { "gocardless" }
        let(:provider) { create(:gocardless_provider, organization:) }

        before do
          allow(GoCardlessPro::Client).to receive(:new)
            .and_raise(GoCardlessPro::ValidationError.new("message" => "Validation failed", "code" => 422))
        end

        it "returns a third-party error" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(
            status: 422,
            error: "Unprocessable Entity",
            code: "third_party_error",
            error_details: {third_party: "GoCardless", thirdparty_error: "Validation failed"}
          )
        end
      end
    end

    context "with account_type partner", :premium do
      let(:organization) { create(:organization, premium_integrations: ["revenue_share"]) }

      let(:create_params) do
        {
          external_id: SecureRandom.uuid,
          name: "Foo Bar",
          account_type: "partner"
        }
      end

      it "returns a success" do
        subject
        expect(response).to have_http_status(:success)

        expect(json[:customer][:lago_id]).to be_present
        expect(json[:customer][:external_id]).to eq(create_params[:external_id])
        expect(json[:customer][:account_type]).to eq(create_params[:account_type])
      end
    end

    context "with integration_customers" do
      let!(:integration) { create(:netsuite_integration, organization:, code: "netsuite") }
      let(:create_params) do
        {
          external_id: SecureRandom.uuid,
          name: "Foo Bar",
          integration_customers: [
            {
              integration_type: "netsuite",
              integration_code: "netsuite",
              sync_with_provider: true
            }
          ]
        }
      end

      it "creates customer with integration customer and returns a success" do
        expect do
          subject
        end.to have_enqueued_job(IntegrationCustomers::CreateJob).with(
          integration_customer_params: {
            integration_type: "netsuite",
            integration_code: "netsuite",
            sync_with_provider: true
          },
          integration:,
          customer: a_kind_of(Customer)
        )
        expect(response).to have_http_status(:success)
      end

      [nil, "bogus"].each do |integration_type|
        context "with #{integration_type.inspect} as integration type" do
          let(:create_params) do
            {
              external_id: SecureRandom.uuid,
              name: "Foo Bar",
              integration_customers: [{integration_type:, integration_code: "netsuite", sync_with_provider: true}.compact]
            }
          end

          it "returns a validation error without creating the customer" do
            expect { subject }.not_to change(organization.customers, :count)

            expect(response).to have_http_status(:unprocessable_content)
            expect(json[:error_details]).to eq(integration_type: ["value_is_invalid"])
          end

          context "when the customer already exists" do
            let(:customer) { create(:customer, organization:, external_id: create_params[:external_id]) }
            let(:integration_customer) { create(:netsuite_customer, customer:, integration:) }

            before { integration_customer }

            it "returns a validation error without modifying the customer or its integrations" do
              expect { subject }.not_to change { customer.reload.attributes }

              expect(response).to have_http_status(:unprocessable_content)
              expect(json[:error_details]).to eq(integration_type: ["value_is_invalid"])
              expect(customer.integration_customers).to eq([integration_customer])
            end
          end
        end
      end

      context "with a QuickBooks integration" do
        let(:nango_requests) { a_request(:any, %r{\Ahttps://api\.nango\.dev/}) }
        let(:quickbooks_integration) { create(:quickbooks_integration, organization:) }
        let(:quickbooks_params) do
          {
            integration_type: "quickbooks",
            integration_code: quickbooks_integration.code,
            external_customer_id: "58",
            sync_with_provider: false
          }
        end
        let(:create_params) do
          {external_id: SecureRandom.uuid, name: "Foo Bar", integration_customers: [quickbooks_params]}
        end

        it "links the customer to the QuickBooks customer and returns it as type quickbooks" do
          expect { subject }.to have_enqueued_job(IntegrationCustomers::CreateJob).with(
            integration_customer_params: quickbooks_params,
            integration: quickbooks_integration,
            customer: a_kind_of(Customer)
          )
          expect(response).to have_http_status(:success)

          perform_enqueued_jobs(only: IntegrationCustomers::CreateJob)

          customer = organization.customers.find_by!(external_id: create_params[:external_id])
          link = customer.integration_customers.sole
          expect(link).to be_a(IntegrationCustomers::QuickbooksCustomer)
          expect(link).to have_attributes(
            integration: quickbooks_integration,
            external_customer_id: "58",
            category: "accounting",
            is_default: true,
            code: quickbooks_integration.code,
            sync_with_provider: false
          )
          expect(nango_requests).not_to have_been_made

          get_with_token(organization, "/api/v1/customers/#{customer.external_id}")

          expect(response).to have_http_status(:ok)
          expect(json[:customer][:integration_customers].sole).to include(
            lago_id: link.id,
            external_customer_id: "58",
            type: "quickbooks",
            integration_code: quickbooks_integration.code,
            category: "accounting",
            is_default: true
          )
        end

        context "when syncing with the provider without an external customer id" do
          let(:quickbooks_params) do
            {integration_type: "quickbooks", integration_code: quickbooks_integration.code, sync_with_provider: true}
          end

          before do
            stub_request(:post, "https://api.nango.dev/action/trigger").to_return(
              status: 200,
              body: File.read(Rails.root.join("spec/fixtures/integration_aggregator/contacts/quickbooks_create_customer_response.json"))
            )
          end

          it "creates the customer in QuickBooks and stores the link to it" do
            expect { subject }.to have_enqueued_job(IntegrationCustomers::CreateJob).with(
              integration_customer_params: quickbooks_params,
              integration: quickbooks_integration,
              customer: a_kind_of(Customer)
            )
            expect(response).to have_http_status(:success)

            perform_enqueued_jobs(only: IntegrationCustomers::CreateJob)

            customer = organization.customers.find_by!(external_id: create_params[:external_id])
            expect(WebMock).to have_requested(:post, "https://api.nango.dev/action/trigger")
              .with(
                body: {
                  action_name: "create-customer",
                  input: {"DisplayName" => "Foo Bar", "Notes" => "Lago customer: #{customer.id} (#{customer.external_id})"}
                },
                headers: {"Provider-Config-Key" => "quickbooks", "Connection-Id" => "quickbooks-test-connection"}
              ).once
            expect(customer.integration_customers.sole).to have_attributes(
              type: "IntegrationCustomers::QuickbooksCustomer",
              integration: quickbooks_integration,
              external_customer_id: "58",
              sync_with_provider: true
            )
          end
        end

        context "when the customer already has a QuickBooks link" do
          let(:customer) { create(:customer, organization:) }
          let!(:quickbooks_customer) do
            create(:quickbooks_customer, customer:, integration: quickbooks_integration, external_customer_id: "58")
          end
          let(:quickbooks_params) do
            {
              id: quickbooks_customer.id,
              integration_type: "quickbooks",
              integration_code: quickbooks_integration.code,
              external_customer_id: "59"
            }
          end
          let(:create_params) do
            {external_id: customer.external_id, name: "Foo Bar", integration_customers: [quickbooks_params]}
          end

          before do
            stub_request(:get, "https://api.nango.dev/proxy/v3/company/1234567890/customer/59")
              .to_return(status: 200, body: {Customer: {Id: "59", SyncToken: "3"}}.to_json)
            stub_request(:post, "https://api.nango.dev/action/trigger")
              .to_return(status: 200, body: {id: "59", syncToken: "4"}.to_json)
          end

          it "stores the new QuickBooks customer id and updates that customer in QuickBooks" do
            expect { subject }.to have_enqueued_job(IntegrationCustomers::UpdateJob).with(
              integration_customer_params: quickbooks_params,
              integration: quickbooks_integration,
              integration_customer: quickbooks_customer
            )
            expect(response).to have_http_status(:success)

            perform_enqueued_jobs(only: IntegrationCustomers::UpdateJob)

            expect(customer.integration_customers.reload).to eq([quickbooks_customer])
            expect(quickbooks_customer.reload.external_customer_id).to eq("59")
            expect(WebMock).to have_requested(:get, "https://api.nango.dev/proxy/v3/company/1234567890/customer/59").once
            expect(WebMock).to have_requested(:post, "https://api.nango.dev/action/trigger")
              .with(body: {action_name: "update-customer", input: hash_including("Id" => "59", "SyncToken" => "3", "DisplayName" => "Foo Bar", "sparse" => true)})
              .once
          end
        end
      end

      context "with a Fonoa integration" do
        let(:fonoa_integration) { create(:fonoa_integration, organization:, code: "fonoa_prod") }
        let(:fonoa_params) { {integration_type: "fonoa", integration_code: "fonoa_prod", code: "my_tax"} }
        let(:create_params) do
          {external_id: SecureRandom.uuid, name: "Foo Bar", integration_customers: [fonoa_params]}
        end

        before { fonoa_integration }

        it "links the customer to Fonoa with the given code and returns the link as type fonoa" do
          expect { subject }.to have_enqueued_job(IntegrationCustomers::CreateJob).with(
            integration_customer_params: fonoa_params,
            integration: fonoa_integration,
            customer: a_kind_of(Customer)
          )
          expect(response).to have_http_status(:success)

          perform_enqueued_jobs(only: IntegrationCustomers::CreateJob)

          customer = organization.customers.find_by!(external_id: create_params[:external_id])
          link = customer.integration_customers.sole
          expect(link).to be_a(IntegrationCustomers::FonoaCustomer)
          expect(customer.tax_customer).to eq(link)
          expect(a_request(:any, /.*/)).not_to have_been_made

          get_with_token(organization, "/api/v1/customers/#{customer.external_id}")

          expect(response).to have_http_status(:ok)
          expect(json[:customer][:integration_customers]).to eq(
            [
              {
                lago_id: link.id,
                external_customer_id: nil,
                type: "fonoa",
                integration_code: "fonoa_prod",
                code: "my_tax",
                is_default: true,
                category: "tax"
              }
            ]
          )
        end

        context "when the item sends an external_customer_id" do
          let(:fonoa_params) { {integration_type: "fonoa", integration_code: "fonoa_prod", external_customer_id: "fonoa-58"} }

          it "links the customer to Fonoa and ignores the external id" do
            subject

            expect(response).to have_http_status(:success)

            perform_enqueued_jobs(only: IntegrationCustomers::CreateJob)

            customer = organization.customers.find_by!(external_id: create_params[:external_id])
            expect(customer.integration_customers.sole).to have_attributes(
              type: "IntegrationCustomers::FonoaCustomer",
              external_customer_id: nil
            )
          end
        end

        context "when no Fonoa integration of the organization matches the integration code" do
          let(:fonoa_integration) { create(:fonoa_integration, organization: create(:organization), code: "fonoa_prod") }

          it "stores no link and returns the customer" do
            expect { subject }.not_to have_enqueued_job(IntegrationCustomers::CreateJob)

            expect(response).to have_http_status(:success)
            expect(IntegrationCustomers::FonoaCustomer.count).to eq(0)
          end
        end

        context "when the customer has an Anrok link" do
          let(:customer) { create(:customer, organization:) }
          let(:anrok_customer) { create(:anrok_customer, customer:) }
          let(:create_params) do
            {
              external_id: customer.external_id,
              name: "Foo Bar",
              integration_customers: [
                {id: anrok_customer.id, integration_type: "anrok", integration_code: anrok_customer.integration.code},
                fonoa_params
              ]
            }
          end

          it "answers success and fails the link job with tax_integration_exists" do
            subject

            expect(response).to have_http_status(:success)
            expect { perform_enqueued_jobs(only: IntegrationCustomers::CreateJob) }
              .to raise_error(ActiveRecord::RecordInvalid, /tax_integration_exists/)
            expect(customer.integration_customers.reload).to eq([anrok_customer])
          end
        end

        context "when the customer has the Fonoa link" do
          let(:customer) { create(:customer, organization:) }
          let(:fonoa_customer) { create(:fonoa_customer, customer:, integration: fonoa_integration) }
          let(:fonoa_params) do
            {id: fonoa_customer.id, integration_type: "fonoa", integration_code: "fonoa_prod"}
          end
          let(:create_params) do
            {external_id: customer.external_id, name: "Foo Bar", integration_customers: [fonoa_params]}
          end

          before { fonoa_customer }

          it "keeps the link without calling a provider" do
            expect { subject }.to have_enqueued_job(IntegrationCustomers::UpdateJob).with(
              integration_customer_params: fonoa_params,
              integration: fonoa_integration,
              integration_customer: fonoa_customer
            )
            expect(response).to have_http_status(:success)

            perform_enqueued_jobs(only: IntegrationCustomers::UpdateJob)

            expect(customer.integration_customers.reload).to eq([fonoa_customer])
            expect(a_request(:any, /.*/)).not_to have_been_made
          end
        end
      end

      context "when no QuickBooks integration of the organization matches the integration code" do
        let(:netsuite_params) do
          {integration_type: "netsuite", integration_code: "netsuite", external_customer_id: "ns-1", sync_with_provider: false}
        end
        let(:create_params) do
          {
            external_id: SecureRandom.uuid,
            name: "Foo Bar",
            integration_customers: [
              {integration_type: "quickbooks", integration_code: "quickbooks", external_customer_id: "58", sync_with_provider: false},
              netsuite_params
            ]
          }
        end

        before { create(:quickbooks_integration, organization: create(:organization), code: "quickbooks") }

        it "links the matched integration only and skips the QuickBooks entry" do
          expect { subject }.to have_enqueued_job(IntegrationCustomers::CreateJob).exactly(:once)
          expect(IntegrationCustomers::CreateJob).to have_been_enqueued.with(
            integration_customer_params: netsuite_params,
            integration:,
            customer: a_kind_of(Customer)
          )
          expect(response).to have_http_status(:success)

          perform_enqueued_jobs(only: IntegrationCustomers::CreateJob)

          customer = organization.customers.find_by!(external_id: create_params[:external_id])
          expect(customer.integration_customers.sole).to be_a(IntegrationCustomers::NetsuiteCustomer)
          expect(IntegrationCustomers::QuickbooksCustomer.count).to eq(0)
          expect(a_request(:any, %r{\Ahttps://api\.nango\.dev/})).not_to have_been_made
        end
      end
    end

    context "with metadata" do
      let(:create_params) do
        {
          external_id: SecureRandom.uuid,
          name: "Foo Bar",
          metadata: [
            {
              key: "Hello",
              value: "Hi",
              display_in_invoice: true
            }
          ]
        }
      end

      it "returns a success" do
        subject

        expect(response).to have_http_status(:success)

        expect(json[:customer][:lago_id]).to be_present
        expect(json[:customer][:external_id]).to eq(create_params[:external_id])

        metadata = json[:customer][:metadata]
        expect(metadata).to be_present
        expect(metadata.first[:key]).to eq("Hello")
        expect(metadata.first[:value]).to eq("Hi")
        expect(metadata.first[:display_in_invoice]).to eq(true)
      end
    end

    context "with invisible characters in email" do
      let(:create_params) do
        {
          external_id: SecureRandom.uuid,
          name: "Foo Bar Inc.",
          email: "foo\u200Cbar@example.com",
          firstname: "Foo",
          lastname: "Bar",
          customer_type: "company",
          currency: "EUR",
          timezone: "America/New_York"
        }
      end

      it "removes invisible characters from email" do
        subject
        expect(response).to have_http_status(:success)
        expect(json[:customer][:email]).to eq("foobar@example.com")
      end

      context "with full range of invisible characters" do
        let(:create_params) do
          {
            external_id: SecureRandom.uuid,
            name: "Foo Bar Inc.",
            email: "foo\u200B\u200C\u200D\u00A0\u200E\u200Fbar@example.com",
            firstname: "Foo",
            lastname: "Bar",
            customer_type: "company"
          }
        end

        it "removes all invisible characters from email" do
          subject
          expect(response).to have_http_status(:success)
          expect(json[:customer][:email]).to eq("foobar@example.com")
        end
      end
    end

    context "with a unicode local-part in email" do
      let(:external_id) { SecureRandom.uuid }
      let(:create_params) do
        {
          external_id:,
          name: "Foo Bar Inc.",
          email: "joão.silva@example.com"
        }
      end

      it "creates the customer and preserves the email" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:customer][:email]).to eq("joão.silva@example.com")
      end

      context "when the customer already exists" do
        before { create(:customer, organization:, external_id:, email: "ascii@example.com") }

        it "updates the email" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:customer][:email]).to eq("joão.silva@example.com")
        end
      end

      context "when the email is malformed" do
        let(:create_params) do
          {
            external_id:,
            name: "Foo Bar Inc.",
            email: "joão.silva@"
          }
        end

        it "returns an unprocessable_entity" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:error_details][:email]).to include("invalid_email_format")
        end
      end
    end

    [
      {
        params: "customer",
        expected_status: :bad_request,
        expected_response: {status: 400, error: "BadRequest: param is missing or the value is empty or invalid: customer"}
      },
      {
        params: {name: "Foo Bar", currency: "invalid"},
        expected_status: :unprocessable_content,
        expected_response: {
          status: 422,
          code: "validation_errors",
          error: "Unprocessable Entity",
          error_details: {
            currency: [
              "value_is_invalid"
            ],
            external_id: [
              "value_is_mandatory"
            ]
          }
        }
      }
    ].each do |test|
      context "with invalid params" do
        let(:create_params) { test[:params] }

        it "returns an unprocessable_entity" do
          subject
          expect(response).to have_http_status(test[:expected_status])
          expect(json).to eq(test[:expected_response])
        end
      end
    end

    context "with invoice_custom_sections" do
      let(:create_params) do
        {
          external_id: SecureRandom.uuid,
          name: "Foo Bar",
          skip_invoice_custom_sections:,
          invoice_custom_section_codes:
        }
      end
      let(:invoice_custom_sections) { create_list(:invoice_custom_section, 2, organization:) }

      before do
        create(
          :billing_entity_applied_invoice_custom_section,
          organization:,
          billing_entity: organization.default_billing_entity,
          invoice_custom_section: invoice_custom_sections[0]
        )
        subject
      end

      context "when sending custom invoice_custom_sections" do
        let(:skip_invoice_custom_sections) { false }
        let(:invoice_custom_section_codes) { invoice_custom_sections.map(&:code) }

        it "returns a success" do
          expect(response).to have_http_status(:success)

          expect(json[:customer][:lago_id]).to be_present
          expect(json[:customer][:external_id]).to eq(create_params[:external_id])

          sections = json[:customer][:applicable_invoice_custom_sections]
          expect(sections).to be_present
          expect(sections.length).to eq(2)
          expect(sections.map { |sec| sec[:code] }).to match_array(invoice_custom_section_codes)
        end
      end

      context "when sending skip_invoice_custom_sections AND invoice_custom_section_codes" do
        let(:skip_invoice_custom_sections) { true }
        let(:invoice_custom_section_codes) { invoice_custom_sections.map(&:code) }

        it "returns an error" do
          expect(response).to have_http_status(:unprocessable_content)

          expect(json[:error_details][:invoice_custom_sections]).to include("skip_sections_and_selected_ids_sent_together")
        end
      end
    end

    context "when an existing Stripe customer replaces customer_balance" do
      let(:customer) { create(:customer, organization:, payment_provider: "stripe", payment_provider_code: stripe_provider.code) }
      let(:funding_section) do
        create(:invoice_custom_section, :system_generated, organization:, code: "funding_instructions_#{customer.id}")
      end
      let(:manual_section) { create(:invoice_custom_section, organization:) }
      let(:create_params) do
        {
          external_id: customer.external_id,
          billing_configuration: {
            payment_provider: "stripe",
            payment_provider_code: stripe_provider.code,
            provider_customer_id: "cus_funding",
            provider_payment_methods: %w[sepa_debit card]
          }
        }
      end

      before do
        create(
          :stripe_customer,
          customer:,
          payment_provider: stripe_provider,
          provider_customer_id: "cus_funding",
          provider_payment_methods: %w[customer_balance]
        )
        create(:customer_applied_invoice_custom_section, organization:, customer:, invoice_custom_section: funding_section)
        create(:customer_applied_invoice_custom_section, organization:, customer:, invoice_custom_section: manual_section)

        allow(::Stripe::Customer).to receive(:update).and_return(BaseService::Result.new)
      end

      it "detaches the funding instructions section and keeps the manual one" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:customer][:billing_configuration][:provider_payment_methods]).to eq(%w[sepa_debit card])
        expect(json[:customer][:applicable_invoice_custom_sections].map { it[:code] }).to eq([manual_section.code])
        expect(customer.reload.system_generated_invoice_custom_sections).to be_empty
        expect(customer.manual_selected_invoice_custom_sections).to eq([manual_section])
        expect(InvoiceCustomSection.find_by(id: funding_section.id)).to be_present
      end

      context "when the payment methods keep customer_balance" do
        let(:create_params) do
          {
            external_id: customer.external_id,
            billing_configuration: {
              payment_provider: "stripe",
              payment_provider_code: stripe_provider.code,
              provider_customer_id: "cus_funding",
              provider_payment_methods: %w[customer_balance]
            }
          }
        end

        it "keeps the funding instructions section attached" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:customer][:applicable_invoice_custom_sections].map { it[:code] })
            .to match_array([manual_section.code, funding_section.code])
          expect(customer.reload.system_generated_invoice_custom_sections).to eq([funding_section])
        end
      end
    end

    context "when billing_entity_code is provided" do
      let(:billing_entity) { create(:billing_entity, organization:) }
      let(:create_params) do
        {
          external_id: SecureRandom.uuid,
          name: "Foo Bar",
          billing_entity_code: billing_entity.code
        }
      end

      it "creates customer associated to the provided billing_entity" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:customer][:billing_entity_code]).to eq(billing_entity.code)
      end
    end
  end

  describe "GET /api/v1/customers/:customer_external_id/portal_url" do
    subject { get_with_token(organization, "/api/v1/customers/#{external_id}/portal_url") }

    let(:customer) { create(:customer, organization:) }
    let(:organization) { create(:organization) }
    let(:external_id) { customer.external_id }

    include_examples "requires API permission", "customer", "write"

    it "returns the portal url" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:customer][:portal_url]).to include("/customer-portal/")
    end

    context "when customer does not belongs to the organization" do
      let(:customer) { create(:customer) }

      it "returns not found error" do
        subject
        expect(response).to have_http_status(:not_found)
      end
    end
  end

  describe "GET /api/v1/customers" do
    subject { get_with_token(organization, "/api/v1/customers", params) }

    let(:params) { {} }
    let(:organization) { create(:organization) }

    before { create_pair(:customer, organization:, country: "DE", state: "Bavaria", zipcode: "80331") }

    include_examples "requires API permission", "customer", "read"

    it "returns all customers from organization" do
      subject

      expect(response).to have_http_status(:ok)
      expect(json[:meta][:total_count]).to eq(2)
      expect(json[:customers][0][:taxes]).not_to be_nil
    end

    context "with N+1 query detection", bullet: {n_plus_one_query: true, unused_eager_loading: false} do
      let(:params) { {per_page: 10} }
      let(:tax) { create(:tax, organization:) }
      let(:integration) { create(:netsuite_integration, organization:) }
      let(:other_integration) { create(:netsuite_integration, organization:) }

      # Created after the outer pair and dated in the future, so the newest customers come first.
      let(:stripe_customer) do
        create(:customer, organization:, payment_provider: "stripe", created_at: 4.minutes.from_now)
      end
      let(:integrated_customer) do
        create(:customer, organization:, payment_provider: "gocardless", created_at: 3.minutes.from_now)
      end
      let(:other_stripe_customer) do
        create(:customer, organization:, payment_provider: "stripe", created_at: 2.minutes.from_now)
      end
      let(:plain_customer) { create(:customer, organization:, created_at: 1.minute.from_now) }
      let(:cashfree_customer) { create(:customer, organization:, payment_provider: "cashfree") }
      let(:adyen_customer) { create(:customer, organization:, payment_provider: "adyen") }
      let(:moneyhash_customer) { create(:customer, organization:, payment_provider: "moneyhash") }

      let(:metadata_by_customer_id) do
        [stripe_customer, integrated_customer, other_stripe_customer].to_h do |customer|
          [
            customer.id,
            [
              create(:customer_metadata, customer:, key: "lead_name", value: customer.external_id),
              create(:customer_metadata, customer:, key: "region", value: "eu")
            ]
          ]
        end
      end

      def sql_query_count(per_page:)
        capture_sql { get_with_token(organization, "/api/v1/customers", {per_page:}) }.count
      end

      before do
        create(:stripe_customer, customer: stripe_customer)
        create(:stripe_customer, customer: other_stripe_customer)
        create(:gocardless_customer, customer: integrated_customer)
        create(:cashfree_customer, customer: cashfree_customer)
        create(:adyen_customer, customer: adyen_customer)
        create(:moneyhash_customer, customer: moneyhash_customer)
        create(:netsuite_customer, customer: integrated_customer, integration:)
        create(:netsuite_customer, customer: other_stripe_customer, integration: other_integration)
        create(:customer_applied_tax, customer: stripe_customer, tax:)
        create(:customer_applied_tax, customer: other_stripe_customer, tax:)
        plain_customer
        metadata_by_customer_id
      end

      it "renders every customer of the page without N+1 queries" do
        subject

        expect(response).to have_http_status(:ok)
        expect(json[:customers].count).to eq(9)
        json[:customers].each do |customer|
          expected_metadata = metadata_by_customer_id.fetch(customer[:lago_id], []).map do |metadata|
            {lago_id: metadata.id, key: metadata.key, value: metadata.value}
          end
          expect(customer[:metadata].map { it.slice(:lago_id, :key, :value) }).to match_array(expected_metadata)
        end

        rendered = json[:customers].index_by { it[:lago_id] }
        expect(rendered[stripe_customer.id][:billing_configuration][:provider_customer_id])
          .to eq(stripe_customer.stripe_customer.provider_customer_id)
        expect(rendered[integrated_customer.id][:billing_configuration][:provider_customer_id])
          .to eq(integrated_customer.gocardless_customer.provider_customer_id)
        expect(rendered[cashfree_customer.id][:billing_configuration][:provider_customer_id])
          .to eq(cashfree_customer.cashfree_customer.provider_customer_id)
        expect(rendered[adyen_customer.id][:billing_configuration][:provider_customer_id])
          .to eq(adyen_customer.adyen_customer.provider_customer_id)
        expect(rendered[moneyhash_customer.id][:billing_configuration][:provider_customer_id])
          .to eq(moneyhash_customer.moneyhash_customer.provider_customer_id)
        expect(rendered[integrated_customer.id][:integration_customers].map { it[:integration_code] })
          .to eq([integration.code])
        expect(rendered[other_stripe_customer.id][:integration_customers].map { it[:integration_code] })
          .to eq([other_integration.code])
        expect(rendered[stripe_customer.id][:taxes].map { it[:code] }).to eq([tax.code])
        expect(rendered[plain_customer.id][:billing_entity_code]).to eq(plain_customer.billing_entity.code)
      end

      it "loads the metadata of the page in one query" do
        metadata_queries = capture_sql { subject }.grep(/FROM "customer_metadata"/)

        expect(response).to have_http_status(:ok)
        expect(json[:customers].count).to eq(9)
        expect(metadata_queries.count).to eq(1)
      end

      context "when comparing pages of different sizes" do
        # Warm schema metadata so only request work differs between page sizes.
        before { get_with_token(organization, "/api/v1/customers", {per_page: 2}) }

        it "runs the same number of queries for a page of 2 and a page of 4" do
          small_page_count = sql_query_count(per_page: 2)
          expect(json[:customers].pluck(:lago_id)).to eq([stripe_customer.id, integrated_customer.id])

          large_page_count = sql_query_count(per_page: 4)
          expect(json[:customers].pluck(:lago_id))
            .to eq([stripe_customer.id, integrated_customer.id, other_stripe_customer.id, plain_customer.id])

          expect(large_page_count).to eq(small_page_count)
        end
      end
    end

    context "with account_type filters" do
      let(:params) { {account_type: %w[partner]} }

      let(:partner) do
        create(:customer, organization:, account_type: "partner")
      end

      before { partner }

      it "returns partner customers" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:customers].count).to eq(1)
        expect(json[:customers].first[:lago_id]).to eq(partner.id)
      end
    end

    context "when filtering by customer_type" do
      let(:params) { {customer_type: "company"} }
      let!(:company) { create(:customer, organization:, customer_type: "company") }
      let(:individual) { create(:customer, organization:, customer_type: "individual") }

      before { individual }

      context "when filtering by company" do
        it "returns company customers" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:customers].count).to eq(1)
          expect(json[:customers].first[:lago_id]).to eq(company.id)
        end
      end
    end

    context "when filtering by has_customer_type" do
      let(:params) { {has_customer_type: true} }
      let!(:company) { create(:customer, organization:, customer_type: "company") }
      let!(:individual) { create(:customer, organization:, customer_type: "individual") }

      context "when filtering by true" do
        it "returns customers with customer_type" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:customers].count).to eq(2)
          expect(json[:customers].pluck(:lago_id)).to match_array([company.id, individual.id])
        end
      end

      context "when filtering by false and customer_type is provided" do
        let(:params) { {has_customer_type: false, customer_type: "company"} }

        it "returns an error" do
          subject
          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to match({
            code: "validation_errors",
            error: "Unprocessable Entity",
            error_details: {customer_type: ["must be nil when has_customer_type is false"]},
            status: 422
          })
        end
      end
    end

    context "when filtering by billing_entity_code" do
      let(:billing_entity) { create(:billing_entity, organization:) }
      let(:customer) { create(:customer, organization:, billing_entity:) }
      let(:params) { {billing_entity_codes: [billing_entity.code]} }

      before { customer }

      it "returns customers for the specified billing entity" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:customers].count).to eq(1)
        expect(json[:customers].first[:lago_id]).to eq(customer.id)
      end

      context "when one of billing entities does not exist" do
        let(:params) { {billing_entity_codes: [billing_entity.code, "non_existent_code"]} }

        it "returns a not found error" do
          subject

          expect(response).to have_http_status(:not_found)
          expect(json[:code]).to eq("billing_entity_not_found")
        end
      end

      context "with invalid billing entity codes" do
        let(:params) { {billing_entity_codes: "invalid_code"} }

        it "ignores the parameter" do
          subject

          expect(response).to have_http_status(:ok)
          expect(json[:customers].count).to eq(3)
          expect(json[:customers].first[:lago_id]).to eq(customer.id)
        end
      end

      context "with two identical billing entity codes" do
        let(:params) { {billing_entity_codes: [billing_entity.code, billing_entity.code]} }

        it "returns customers for the specified billing entity" do
          subject

          expect(response).to have_http_status(:ok)
          expect(json[:customers].count).to eq(1)
          expect(json[:customers].first[:lago_id]).to eq(customer.id)
        end
      end
    end

    context "when filtering by external_id" do
      let(:params) { {external_id: customer.external_id} }
      let!(:customer) { create(:customer, organization:) }

      it "returns customers with matching external_id" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:customers].count).to eq(1)
        expect(json[:customers].pluck(:lago_id)).to eq([customer.id])
      end
    end

    context "when filtering by countries" do
      let(:params) { {countries: ["US", "FR"]} }

      let!(:customer) { create(:customer, organization:, country: "US") }
      let!(:customer2) { create(:customer, organization:, country: "FR") }

      it "returns only two customers" do
        subject
        expect(response).to have_http_status(:success)
        expect(json[:customers].count).to eq(2)
        expect(json[:customers].map { |customer| customer[:lago_id] }).to match_array([customer.id, customer2.id])
      end

      context "when filtering by invalid country" do
        let(:params) { {countries: ["INVALID"]} }

        it "returns no customers" do
          subject
          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to match({
            code: "validation_errors",
            error: "Unprocessable Entity",
            error_details: {countries: {"0": [/must be one of: AD, .*XK$/]}},
            status: 422
          })
        end
      end
    end

    context "when filtering by states" do
      let(:params) { {states: ["CA", "Paris"]} }
      let!(:customer) { create(:customer, organization:, state: "CA") }
      let!(:customer2) { create(:customer, organization:, state: "Paris") }

      it "returns only two customers" do
        subject
        expect(response).to have_http_status(:success)
        expect(json[:customers].count).to eq(2)
        expect(json[:customers].map { |customer| customer[:lago_id] }).to match_array([customer.id, customer2.id])
      end
    end

    context "when filtering by zipcodes" do
      let(:params) { {zipcodes: ["10115", "75001"]} }
      let!(:customer) { create(:customer, organization:, zipcode: "10115") }
      let!(:customer2) { create(:customer, organization:, zipcode: "75001") }

      it "returns only two customers" do
        subject
        expect(response).to have_http_status(:success)
        expect(json[:customers].count).to eq(2)
        expect(json[:customers].map { |customer| customer[:lago_id] }).to match_array([customer.id, customer2.id])
      end
    end

    context "when filtering by currencies" do
      let(:params) { {currencies: ["AED", "CAD"]} }
      let!(:customer) { create(:customer, organization:, currency: "AED") }
      let!(:customer2) { create(:customer, organization:, currency: "CAD") }

      it "returns only two customers" do
        subject
        expect(response).to have_http_status(:success)
        expect(json[:customers].count).to eq(2)
        expect(json[:customers].map { |customer| customer[:lago_id] }).to match_array([customer.id, customer2.id])
      end

      context "when filtering by invalid currency" do
        let(:params) { {currencies: ["INVALID"]} }

        it "returns no customers" do
          subject
          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to match({
            code: "validation_errors",
            error: "Unprocessable Entity",
            error_details: {currencies: {"0": [/must be one of: AED, AFN.*ZMW$/]}},
            status: 422
          })
        end
      end
    end

    context "when filtering by has_tax_identification_number" do
      let(:params) { {has_tax_identification_number: true} }
      let!(:customer) { create(:customer, organization:, tax_identification_number: "1234567890") }

      it "returns only the customer with a tax identification number" do
        subject
        expect(response).to have_http_status(:success)
        expect(json[:customers].count).to eq(1)
        expect(json[:customers].map { |customer| customer[:lago_id] }).to match_array([customer.id])
      end

      context "when filtering by false" do
        let(:params) { {has_tax_identification_number: false} }

        it "returns only the customer without a tax identification number" do
          subject
          expect(response).to have_http_status(:success)
          expect(json[:customers].count).to eq(2)
          expect(json[:customers].map { |customer| customer[:lago_id] }).not_to include(customer.id)
        end
      end

      context "when filtering by invalid value" do
        let(:params) { {has_tax_identification_number: "invalid"} }

        it "returns no customers" do
          subject
          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to match({
            code: "validation_errors",
            error: "Unprocessable Entity",
            error_details: {has_tax_identification_number: ["must be one of: true, false"]},
            status: 422
          })
        end
      end
    end

    context "when filtering by metadata" do
      let(:params) { {metadata: {is_synced: "true", last_synced_at: "2025-01-01", first_synced_at: ""}} }
      let!(:customer) { create(:customer, organization:) }

      before do
        create(:customer_metadata, customer:, key: "is_synced", value: "true")
        create(:customer_metadata, customer:, key: "last_synced_at", value: "2025-01-01")
      end

      it "returns only the customer with the specified metadata" do
        subject

        expect(response).to have_http_status(:ok)
        expect(json[:customers].count).to eq(1)
        expect(json[:customers].map { |customer| customer[:lago_id] }).to match_array([customer.id])
      end

      context "when filtering by invalid metadata" do
        let(:params) { {metadata: {nested: {deeply: true}, is_synced: ["true"]}} }

        it "returns no customers" do
          subject
          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to match({
            code: "validation_errors",
            error: "Unprocessable Entity",
            error_details: {metadata: {is_synced: ["must be a string"], nested: ["must be a string"]}},
            status: 422
          })
        end
      end
    end

    context "when the search term contains a null byte" do
      let(:params) { {search_term: "a\u0000b"} }

      it "ignores the null byte instead of returning a 500" do
        subject

        expect(response).to have_http_status(:success)
      end
    end

    context "when filtering by search_term" do
      let(:params) { {search_term: "oo b"} }
      let!(:customer) { create(:customer, organization:, name: "Foo Bar") }

      it "returns customers for the specified search_term" do
        subject

        expect(response).to have_http_status(:ok)

        expect(json[:customers].count).to eq(1)
        expect(json[:customers].first[:lago_id]).to eq(customer.id)
      end
    end
  end

  describe "GET /api/v1/customers/:customer_id" do
    subject { get_with_token(organization, "/api/v1/customers/#{external_id}") }

    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:) }
    let(:external_id) { customer.external_id }

    context "when customer exists" do
      include_examples "requires API permission", "customer", "read"

      it "returns the customer" do
        subject

        expect(response).to have_http_status(:ok)
        expect(json[:customer][:lago_id]).to eq(customer.id)
        expect(json[:customer][:taxes]).not_to be_nil
      end
    end

    context "when customer does not exist" do
      let(:external_id) { SecureRandom.uuid }

      it "returns a not found error" do
        subject
        expect(response).to have_http_status(:not_found)
      end
    end
  end

  describe "DELETE /api/v1/customers/:customer_id" do
    subject { delete_with_token(organization, "/api/v1/customers/#{external_id}") }

    let(:organization) { create(:organization) }
    let!(:customer) { create(:customer, organization:) }
    let(:external_id) { customer.external_id }

    include_examples "requires API permission", "customer", "write"

    it "deletes a customer" do
      expect { subject }.to change(Customer, :count).by(-1)
    end

    it "returns deleted customer" do
      subject

      expect(response).to have_http_status(:success)

      expect(json[:customer][:lago_id]).to eq(customer.id)
      expect(json[:customer][:external_id]).to eq(customer.external_id)
    end

    context "when customer does not exist" do
      let(:external_id) { SecureRandom.uuid }

      it "returns not_found error" do
        subject
        expect(response).to have_http_status(:not_found)
      end
    end
  end

  describe "POST /api/v1/customers/:external_customer_id/checkout_url" do
    subject do
      post_with_token(organization, "/api/v1/customers/#{customer.external_id}/checkout_url")
    end

    let(:organization) { create(:organization) }
    let(:stripe_provider) { create(:stripe_provider, organization:) }
    let(:customer) { create(:customer, organization:) }

    before do
      create(
        :stripe_customer,
        customer_id: customer.id,
        payment_provider: stripe_provider,
        is_default: true
      )

      customer.update!(payment_provider: "stripe", payment_provider_code: stripe_provider.code)

      allow(::Stripe::Checkout::Session).to receive(:create)
        .and_return({"url" => "https://example.com"})
    end

    include_examples "requires API permission", "customer", "write"

    it "returns the new generated checkout url" do
      subject

      expect(response).to have_http_status(:success)

      expect(json[:customer][:checkout_url]).to eq("https://example.com")
    end

    context "when the customer is not found" do
      subject do
        post_with_token(organization, "/api/v1/customers/unknown/checkout_url", {code: "unknown"})
      end

      it "returns a not found error" do
        subject

        expect(response).to be_not_found_error("customer")
      end
    end

    context "with a code without multi_connection" do
      subject do
        post_with_token(organization, "/api/v1/customers/#{customer.external_id}/checkout_url", {code: "unknown"})
      end

      it "ignores it and uses the customer's payment provider" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:customer]).to include(payment_provider: "stripe", payment_provider_code: stripe_provider.code)
      end
    end

    context "with multi_connection" do
      subject do
        post_with_token(organization, "/api/v1/customers/#{customer.external_id}/checkout_url", params)
      end

      let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
      let(:gocardless_provider) { create(:gocardless_provider, organization:) }
      let(:connection) do
        create(:gocardless_customer, customer:, payment_provider: gocardless_provider, code: "gocardless_eu", is_default: false)
      end
      let(:params) { {} }

      before do
        connection

        allow(PaymentProviderCustomers::GocardlessService).to receive(:call)
          .and_return(BaseResult[:checkout_url].new.tap { |r| r.checkout_url = "https://gocardless.test" })
      end

      it "returns the checkout url of the default connection" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:customer]).to eq(
          lago_customer_id: customer.id,
          external_customer_id: customer.external_id,
          payment_provider: "stripe",
          payment_provider_code: stripe_provider.code,
          checkout_url: "https://example.com"
        )
      end

      context "with the code of a connection" do
        let(:params) { {code: "gocardless_eu"} }

        it "returns the checkout url of that connection" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:customer]).to eq(
            lago_customer_id: customer.id,
            external_customer_id: customer.external_id,
            payment_provider: "gocardless",
            payment_provider_code: gocardless_provider.code,
            checkout_url: "https://gocardless.test"
          )
          expect(PaymentProviderCustomers::GocardlessService).to have_received(:call)
            .with(:generate_checkout_url, connection, send_webhook: false)
        end
      end

      context "with an unknown code" do
        let(:params) { {code: "unknown"} }

        it "returns a not found error" do
          subject

          expect(response).to be_not_found_error("payment_provider_customer")
          expect(::Stripe::Checkout::Session).not_to have_received(:create)
        end
      end
    end
  end
end
