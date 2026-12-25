# frozen_string_literal: true

require "rails_helper"

RSpec.describe Api::V1::InvoicesController do
  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:tax) { create(:tax, :applied_to_billing_entity, organization:, rate: 20) }
  let(:section_1) { create(:invoice_custom_section, organization:, code: "section_code_1") }

  before { tax }

  describe "POST /api/v1/invoices" do
    subject { post_with_token(organization, "/api/v1/invoices", {invoice: create_params}) }

    let(:add_on_first) { create(:add_on, code: "first", organization:) }
    let(:add_on_second) { create(:add_on, code: "second", amount_cents: 400, organization:) }
    let(:customer_external_id) { customer.external_id }
    let(:invoice_display_name) { "Invoice item #1" }
    let(:create_params) do
      {
        external_customer_id: customer_external_id,
        currency: "EUR",
        fees: [
          {
            add_on_code: add_on_first.code,
            invoice_display_name:,
            unit_amount_cents: 1200,
            units: 2,
            description: "desc-123",
            tax_codes: [tax.code]
          },
          {
            add_on_code: add_on_second.code
          }
        ],
        invoice_custom_section: {invoice_custom_section_codes: [section_1.code]}
      }
    end

    include_examples "requires API permission", "invoice", "write"

    it "creates an invoice" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:invoice]).to include(
        lago_id: String,
        issuing_date: Time.current.to_date.to_s,
        invoice_type: "one_off",
        fees_amount_cents: 2800,
        taxes_amount_cents: 560,
        total_amount_cents: 3360,
        currency: "EUR"
      )

      fee = json[:invoice][:fees].find { |f| f[:item][:code] == "first" }

      expect(fee[:item][:invoice_display_name]).to eq(invoice_display_name)
      expect(json[:invoice][:applied_taxes][0][:tax_code]).to eq(tax.code)
      expect(json[:invoice][:applied_invoice_custom_sections].size).to eq(1)
      expect(json[:invoice][:applied_invoice_custom_sections].first[:code]).to eq(section_1.code)
    end

    context "when customer does not exist" do
      let(:customer_external_id) { SecureRandom.uuid }

      it "returns a not found error" do
        subject
        expect(response).to have_http_status(:not_found)
      end
    end

    context "when the customer has no payment provider code and the organization has several stripe connections" do
      let(:customer) { create(:customer, organization:, payment_provider: "stripe", payment_provider_code: nil) }

      before do
        create(:stripe_provider, organization:, code: "stripe_a")
        create(:stripe_provider, organization:, code: "stripe_b")
      end

      it "creates the invoice" do
        subject

        expect(response).to have_http_status(:success)
      end
    end

    context "when add_on does not exist" do
      let(:create_params) do
        {
          external_customer_id: customer_external_id,
          currency: "EUR",
          fees: [
            {
              add_on_code: add_on_first.code,
              unit_amount_cents: 1200,
              units: 2,
              description: "desc-123"
            },
            {
              add_on_code: "invalid"
            }
          ]
        }
      end

      it "returns a not found error" do
        subject
        expect(response).to have_http_status(:not_found)
      end
    end

    context "when skip_psp is true" do
      let(:create_params) do
        {
          external_customer_id: customer_external_id,
          currency: "EUR",
          skip_psp: true,
          fees: [
            {
              add_on_code: add_on_first.code,
              unit_amount_cents: 1200,
              units: 2
            }
          ]
        }
      end

      it "returns a success" do
        subject
        expect(response).to have_http_status(:success)
      end
    end

    context "with a purchase_order_number" do
      let(:create_params) do
        {
          external_customer_id: customer_external_id,
          currency: "EUR",
          purchase_order_number: "  PO-12345  ",
          fees: [
            {
              add_on_code: add_on_first.code,
              unit_amount_cents: 1200,
              units: 2
            }
          ]
        }
      end

      it "creates an invoice with the normalized purchase order number" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:invoice][:purchase_order_number]).to eq("PO-12345")
      end
    end

    context "with a payment_term" do
      let(:payment_term) { {term_type: "day_of_month", day_of_month: 10, month_offset: 1} }
      let(:create_params) do
        {
          external_customer_id: customer_external_id,
          currency: "EUR",
          payment_term:,
          fees: [
            {
              add_on_code: add_on_first.code,
              unit_amount_cents: 1200,
              units: 2
            }
          ]
        }
      end

      it "creates an invoice with the given term" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:invoice][:payment_term]).to eq(term_type: "day_of_month", day_of_month: 10, month_offset: 1)
        expect(Invoice.find(json[:invoice][:lago_id]).payment_term_source).to eq("invoice")
      end

      context "when the payment_term is not an object" do
        let(:payment_term) { "net 30" }

        it "returns a validation error" do
          subject

          expect(response).to have_http_status(:unprocessable_entity)
          expect(json[:error_details][:payment_term]).to eq(["invalid_format"])
        end
      end
    end

    context "with connections" do
      let(:gocardless_connection) { create(:gocardless_customer, customer:, code: "gocardless_eu") }
      let(:netsuite_connection) { create(:netsuite_customer, customer:, code: "netsuite_main") }
      let(:connections) do
        {
          payment: {code: "gocardless_eu"},
          tax: {behavior: "skip"},
          accounting: {code: "netsuite_main"},
          crm: {behavior: "inherit"}
        }
      end

      before do
        gocardless_connection
        netsuite_connection

        create_params[:connections] = connections
        organization.enable_feature_flag!(:multi_connection)
      end

      it "snapshots the connections on the invoice" do
        subject

        expect(response).to have_http_status(:success)

        invoice = Invoice.find(json[:invoice][:lago_id])
        expect(invoice.invoice_connections).to match_array([
          have_attributes(category: "payment", payment_provider_customer_id: gocardless_connection.id, integration_customer_id: nil),
          have_attributes(category: "accounting", payment_provider_customer_id: nil, integration_customer_id: netsuite_connection.id)
        ])
      end

      context "when connections are invalid" do
        let(:connections) { {payment: {code: "unknown_connection"}} }

        it "returns a validation error" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:error_details][:connections]).to eq(["connection_not_found"])
        end
      end

      context "when connections are malformed" do
        let(:connections) { {payment: {behavior: "unknown"}} }

        it "returns a validation error" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:error_details][:connections]).to eq(["invalid_connection_behavior"])
        end
      end

      context "when the multi_connection flag is disabled" do
        before { organization.disable_feature_flag!(:multi_connection) }

        it "returns a forbidden error" do
          subject

          expect(response).to have_http_status(:forbidden)
          expect(json[:code]).to eq("feature_unavailable")
        end
      end
    end

    context "when multi_entity_billing feature flag is enabled" do
      let(:other_billing_entity) { create(:billing_entity, organization:) }

      before do
        create(:tax, :applied_to_billing_entity, billing_entity: other_billing_entity, organization:, rate: 20)
      end

      context "with a known billing_entity_code" do
        let(:create_params) do
          {
            external_customer_id: customer_external_id,
            currency: "EUR",
            billing_entity_code: other_billing_entity.code,
            fees: [{add_on_code: add_on_first.code, unit_amount_cents: 1200, units: 2}]
          }
        end

        it "stamps the invoice with the resolved billing entity" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:invoice][:billing_entity_code]).to eq(other_billing_entity.code)
        end
      end

      context "with an unknown billing_entity_code" do
        let(:create_params) do
          {
            external_customer_id: customer_external_id,
            currency: "EUR",
            billing_entity_code: "unknown_code",
            fees: [{add_on_code: add_on_first.code, unit_amount_cents: 1200, units: 2}]
          }
        end

        it "returns a not found error" do
          subject

          expect(response).to be_not_found_error("billing_entity")
        end
      end

      context "without billing_entity_code" do
        let(:create_params) do
          {
            external_customer_id: customer_external_id,
            currency: "EUR",
            fees: [{add_on_code: add_on_first.code, unit_amount_cents: 1200, units: 2}]
          }
        end

        it "stamps the invoice with the customer's billing entity" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:invoice][:billing_entity_code]).to eq(customer.billing_entity.code)
        end
      end
    end
  end

  describe "PUT /api/v1/invoices/:id" do
    subject do
      put_with_token(organization, "/api/v1/invoices/#{invoice_id}", {invoice: update_params})
    end

    let(:invoice) { create(:invoice, customer:, organization:) }
    let(:invoice_id) { invoice.id }

    let(:update_params) do
      {payment_status: "succeeded"}
    end

    include_examples "requires API permission", "invoice", "write"

    it "updates an invoice" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:invoice][:lago_id]).to eq(invoice.id)
      expect(json[:invoice][:payment_status]).to eq("succeeded")
    end

    context "when invoice does not exist" do
      let(:invoice_id) { SecureRandom.uuid }

      it "returns a not found error" do
        subject

        expect(response).to have_http_status(:not_found)
      end
    end

    context "when the invoice is a credit purchase hidden until its payment" do
      let(:invoice) { create(:invoice, :credit_purchase, :open, customer:, organization:) }

      it "returns a not found error without settling it" do
        expect { subject }.not_to change { invoice.reload.attributes }

        expect(response).to have_http_status(:not_found)
        expect(json[:code]).to eq("invoice_not_found")
        expect(Invoices::ResolveCreditPurchasePaymentJob).not_to have_been_enqueued
      end
    end

    context "when invoice is voided" do
      let(:invoice) { create(:invoice, :voided, customer:, organization:) }

      it "returns a method not allowed error and does not update the invoice" do
        expect { subject }.not_to change { invoice.reload.payment_status }

        expect(response).to have_http_status(:method_not_allowed)
        expect(json[:code]).to eq("update_on_voided_invoice")
      end
    end

    context "with metadata" do
      let(:update_params) do
        {
          metadata: [
            {
              key: "Hello",
              value: "Hi"
            }
          ]
        }
      end

      it "returns a success" do
        subject

        metadata = json[:invoice][:metadata]
        expect(response).to have_http_status(:success)

        expect(json[:invoice][:lago_id]).to eq(invoice.id)

        expect(metadata).to be_present
        expect(metadata.first[:key]).to eq("Hello")
        expect(metadata.first[:value]).to eq("Hi")
      end

      context "when the database refuses a key that a concurrent update has just added" do
        let(:invoice) { create(:invoice, customer:, organization:, payment_status: :pending) }
        let(:invoice_metadata) { create(:invoice_metadata, invoice:, key: "test", value: "1") }
        let(:update_params) do
          {
            payment_status: "succeeded",
            metadata: [
              {id: invoice_metadata.id, key: "test", value: "1"},
              {key: "test", value: "2"}
            ]
          }
        end

        before do
          # The concurrent request committed between the uniqueness check and the insert:
          # only the unique index can refuse the key.
          uniqueness_validator = Metadata::InvoiceMetadata.validators_on(:key)
            .find { it.is_a?(ActiveRecord::Validations::UniquenessValidator) }
          allow(uniqueness_validator).to receive(:validate_each)
        end

        it "returns a validation error on key without updating the invoice" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(
            status: 422,
            error: "Unprocessable Entity",
            code: "validation_errors",
            error_details: {key: ["value_already_exist"]}
          )
          expect(invoice.reload).to be_payment_pending
          expect(invoice.metadata.pluck(:key, :value)).to eq([["test", "1"]])
        end
      end
    end
  end

  describe "GET /api/v1/invoices/:id" do
    subject { get_with_token(organization, "/api/v1/invoices/#{invoice_id}") }

    let(:invoice) { create(:invoice, customer:, organization:) }
    let(:invoice_id) { invoice.id }

    include_examples "requires API permission", "invoice", "read"

    it "returns an invoice" do
      charge_filter = create(:charge_filter)
      create(:fee, invoice_id: invoice.id, charge_filter:)

      subject

      expect(response).to have_http_status(:success)
      expect(json[:invoice]).to include(
        lago_id: invoice.id,
        payment_status: invoice.payment_status,
        status: invoice.status,
        prepaid_credit_amount_cents: 0,
        prepaid_granted_credit_amount_cents: nil,
        prepaid_purchased_credit_amount_cents: nil,
        customer: Hash,
        subscriptions: [],
        credits: [],
        applied_taxes: [],
        applied_invoice_custom_sections: []
      )
      expect(json[:invoice][:fees].first).to include(lago_charge_filter_id: charge_filter.id)
    end

    context "when a progressive billing credit was applied to a charge fee" do
      let(:charge_fee) do
        create(:charge_fee, invoice:, precise_coupons_amount_cents: 2000, progressive_billing_credit_amount_cents: 1500)
      end
      let(:subscription_fee) { create(:fee, invoice:) }

      before do
        charge_fee
        subscription_fee
      end

      it "returns the progressive billing credit amount of each fee" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:invoice][:fees].to_h { [it[:lago_id], it[:progressive_billing_credit_amount_cents]] })
          .to eq(charge_fee.id => 1500, subscription_fee.id => 0)
      end
    end

    context "when the invoice has a product fee" do
      let(:product) do
        create(:product, organization:, code: "compute", name: "Compute", description: "Compute usage")
      end
      let(:rate_card) { create(:rate_card, organization:, product:) }
      let(:rate_card_rate) { create(:rate_card_rate, organization:, rate_card:) }

      before do
        create(
          :fee,
          fee_type: "product",
          invoice:,
          invoiceable: product,
          rate_card_rate:,
          subscription: nil,
          invoice_display_name: nil
        )
      end

      it "returns the product fee" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:invoice][:fees].sole[:item]).to include(
          type: "product",
          code: "compute",
          name: "Compute",
          description: "Compute usage",
          invoice_display_name: "Compute",
          lago_item_id: product.id,
          item_type: "Product"
        )
      end
    end

    context "when customer has an integration customer" do
      let!(:netsuite_customer) { create(:netsuite_customer, customer:) }

      it "returns an invoice with customer having integration customers" do
        subject

        expect(json[:invoice][:customer][:integration_customers].first).to include(lago_id: netsuite_customer.id)
      end
    end

    context "when invoice does not exist" do
      let(:invoice_id) { SecureRandom.uuid }

      it "returns not found" do
        subject
        expect(response).to have_http_status(:not_found)
      end
    end

    context "when invoices belongs to an other organization" do
      let(:invoice) { create(:invoice) }

      it "returns not found" do
        subject
        expect(response).to have_http_status(:not_found)
      end
    end

    context "when invoice has a fee for a deleted billable metric" do
      let(:billable_metric) { create(:billable_metric, :deleted) }
      let(:billable_metric_filter) { create(:billable_metric_filter, :deleted, billable_metric:) }
      let(:charge_filter) do
        create(:charge_filter, :deleted, charge:, properties: {amount: "10"})
      end
      let(:charge_filter_value) do
        create(
          :charge_filter_value,
          :deleted,
          charge_filter:,
          billable_metric_filter:,
          values: [billable_metric_filter.values.first]
        )
      end
      let(:fee) { create(:charge_fee, invoice:, charge_filter:, charge:) }

      let(:charge) do
        create(:standard_charge, :deleted, billable_metric:)
      end

      before do
        charge
        fee
        charge_filter_value
      end

      it "returns the invoice with the deleted resources" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:invoice]).to include(
          lago_id: invoice.id,
          payment_status: invoice.payment_status,
          status: invoice.status,
          customer: Hash,
          subscriptions: [],
          credits: [],
          applied_taxes: []
        )

        json_fee = json[:invoice][:fees].first
        expect(json_fee[:lago_charge_filter_id]).to eq(charge_filter.id)
        expect(json_fee[:item]).to include(
          type: "charge",
          code: billable_metric.code,
          name: billable_metric.name
        )
      end
    end
  end

  describe "GET /api/v1/invoices" do
    it_behaves_like "an invoice index endpoint" do
      subject { get_with_token(organization, "/api/v1/invoices", params) }

      [:external_customer_id, :customer_external_id].each do |param_name|
        context "with #{param_name} params" do
          let(:params) { {param_name => external_customer_id} }

          let!(:matching_invoice) { create(:invoice, customer:, organization:) }
          let(:external_customer_id) { customer.external_id }

          before do
            another_customer = create(:customer, organization:)
            create(:invoice, customer: another_customer, organization:)
          end

          it "returns invoices of the customer" do
            subject

            expect(response).to have_http_status(:success)
            expect(json[:invoices].count).to eq(1)
            expect(json[:invoices].first[:lago_id]).to eq(matching_invoice.id)
          end

          context "with deleted customer" do
            let(:params) { {external_customer_id:} }
            let(:customer) { create(:customer, :deleted, organization:) }
            let(:external_customer_id) { customer.external_id }
            let!(:matching_invoice) { create(:invoice, customer:, organization:) }

            it "returns the invoices of the customer" do
              subject

              expect(response).to have_http_status(:success)
              expect(json[:invoices].count).to eq(1)
              expect(json[:invoices].first[:lago_id]).to eq(matching_invoice.id)
              expect(json[:invoices].first[:customer][:lago_id]).to eq(customer.id)
            end
          end
        end
      end
    end

    context "with N+1 query detection on customer associations", bullet: {n_plus_one_query: true, unused_eager_loading: false} do
      let(:other_billing_entity) { create(:billing_entity, organization:) }

      before do
        [customer.billing_entity, other_billing_entity].each do |billing_entity|
          invoice_customer = create(
            :customer,
            organization:,
            billing_entity:,
            payment_provider: "stripe",
            payment_provider_code: "stripe_code"
          )
          create(:stripe_customer, customer: invoice_customer)
          create(:netsuite_customer, customer: invoice_customer)
          create(:hubspot_customer, customer: invoice_customer)
          create(:customer_metadata, customer: invoice_customer, organization:)

          create(:invoice, customer: invoice_customer, organization:, billing_entity:)
        end
      end

      it "does not trigger N+1 queries on customer and nested associations" do
        get_with_token(organization, "/api/v1/invoices", {})

        expect(response).to have_http_status(:success)
        expect(json[:invoices].count).to eq(2)
        json[:invoices].each do |invoice|
          expect(invoice[:customer][:billing_configuration][:provider_customer_id]).to be_present
          expect(invoice[:customer][:integration_customers]).to be_present
          expect(invoice[:customer][:metadata]).to be_present
        end
      end
    end

    context "when the result set exceeds the graphql cap" do
      before do
        stub_const("BaseQuery::CappedTotalCount::MAX_COUNTED_RECORDS", 1)
        create(:invoice, customer:, organization:)
        create(:invoice, customer:, organization:)
      end

      it "still returns the exact total count" do
        get_with_token(organization, "/api/v1/invoices", page: 1, per_page: 1)

        expect(response).to have_http_status(:success)
        expect(json[:meta][:total_count]).to eq(2)
        expect(json[:meta]).not_to have_key(:total_count_capped)
      end
    end

    context "with per_page above the maximum page size" do
      subject { get_with_token(organization, "/api/v1/invoices", per_page: 1_000_000_000) }

      it "returns a validation error" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:error_details]).to eq(per_page: ["value_is_out_of_range"])
      end
    end

    describe "pagination params validation" do
      subject { get_with_token(organization, "/api/v1/invoices", params) }

      let(:max_page_size_env) { nil }

      before do
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with("LAGO_API_PAGINATION_MAX_PAGE_SIZE").and_return(max_page_size_env)
      end

      [
        [{page: 0}, {page: 1, limit: 100}],
        [{page: -1}, {page: 1, limit: 100}],
        [{page: "null"}, {page: 1, limit: 100}],
        [{page: "1.5"}, {page: 1, limit: 100}],
        [{page: "02"}, {page: 2, limit: 100}],
        [{per_page: 0}, {page: 1, limit: 100}],
        [{per_page: -1}, {page: 1, limit: 100}],
        [{per_page: "abc"}, {page: 1, limit: 100}],
        [{per_page: "0x10"}, {page: 1, limit: 100}],
        [{per_page: "010"}, {page: 1, limit: 10}],
        [{per_page: "+5"}, {page: 1, limit: 5}],
        [{per_page: " 5"}, {page: 1, limit: 5}],
        [{page: 0, per_page: 0}, {page: 1, limit: 100}]
      ].each do |given_params, pagination|
        context "with #{given_params}" do
          let(:params) { given_params }

          before { allow(InvoicesQuery).to receive(:call).and_call_original }

          it "falls back to a valid page and page size" do
            subject

            expect(response).to have_http_status(:success)
            expect(InvoicesQuery).to have_received(:call).with(hash_including(pagination:))
          end
        end
      end

      [{per_page: "+1000000000"}, {per_page: "1_000_000_000"}, {per_page: " 1000000000"}].each do |large_params|
        context "with #{large_params}" do
          let(:params) { large_params }

          it "returns a validation error" do
            subject

            expect(response).to have_http_status(:unprocessable_content)
            expect(json[:error_details]).to eq(per_page: ["value_is_out_of_range"])
          end
        end
      end

      context "with blank page and per_page" do
        let(:params) { {page: "", per_page: ""} }

        it "returns the invoices" do
          subject

          expect(response).to have_http_status(:success)
        end
      end

      context "without page and per_page" do
        let(:params) { {} }

        before { allow(InvoicesQuery).to receive(:call).and_call_original }

        it "uses the default page size" do
          subject

          expect(response).to have_http_status(:success)
          expect(InvoicesQuery).to have_received(:call).with(hash_including(pagination: {page: 1, limit: 100}))
        end
      end

      context "when the env var is unset" do
        context "with per_page equal to the default limit" do
          let(:params) { {per_page: 200} }

          it "returns the invoices" do
            subject

            expect(response).to have_http_status(:success)
          end
        end

        context "with per_page above the default limit" do
          let(:params) { {per_page: 201} }

          it "returns a validation error" do
            subject

            expect(response).to have_http_status(:unprocessable_content)
            expect(json[:error_details]).to eq(per_page: ["value_is_out_of_range"])
          end
        end
      end

      context "when the env var is 50" do
        let(:max_page_size_env) { "50" }

        context "with per_page equal to the limit" do
          let(:params) { {per_page: 50} }

          it "returns the invoices" do
            subject

            expect(response).to have_http_status(:success)
          end
        end

        context "with per_page above the limit" do
          let(:params) { {per_page: 51} }

          it "returns a validation error" do
            subject

            expect(response).to have_http_status(:unprocessable_content)
            expect(json[:error_details]).to eq(per_page: ["value_is_out_of_range"])
          end
        end
      end

      %w[abc 0].each do |invalid_env|
        context "when the env var is #{invalid_env.inspect}" do
          let(:max_page_size_env) { invalid_env }

          context "with per_page equal to the default limit" do
            let(:params) { {per_page: 200} }

            it "returns the invoices" do
              subject

              expect(response).to have_http_status(:success)
            end
          end

          context "with per_page above the default limit" do
            let(:params) { {per_page: 201} }

            it "returns a validation error" do
              subject

              expect(response).to have_http_status(:unprocessable_content)
              expect(json[:error_details]).to eq(per_page: ["value_is_out_of_range"])
            end
          end
        end
      end

      context "when the organization pagination_max_page_size is 500" do
        let(:organization) { create(:organization, pagination_max_page_size: 500) }

        context "with per_page equal to the organization limit" do
          let(:params) { {per_page: 500} }

          it "returns the invoices" do
            subject

            expect(response).to have_http_status(:success)
          end
        end

        context "with per_page above the organization limit" do
          let(:params) { {per_page: 501} }

          it "returns a validation error" do
            subject

            expect(response).to have_http_status(:unprocessable_content)
            expect(json[:error_details]).to eq(per_page: ["value_is_out_of_range"])
          end
        end
      end

      context "when the organization pagination_max_page_size is 10 and the env var is 1000" do
        let(:organization) { create(:organization, pagination_max_page_size: 10) }
        let(:max_page_size_env) { "1000" }
        let(:params) { {per_page: 11} }

        it "returns a validation error" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:error_details]).to eq(per_page: ["value_is_out_of_range"])
        end
      end

      context "when the organization pagination_max_page_size is below the default page size" do
        let(:organization) { create(:organization, pagination_max_page_size: 50) }

        before { allow(InvoicesQuery).to receive(:call).and_call_original }

        context "without per_page" do
          let(:params) { {} }

          it "uses the organization limit as the page size" do
            subject

            expect(response).to have_http_status(:success)
            expect(InvoicesQuery).to have_received(:call).with(hash_including(pagination: {page: 1, limit: 50}))
          end
        end

        context "with a blank per_page" do
          let(:params) { {per_page: ""} }

          it "uses the organization limit as the page size" do
            subject

            expect(response).to have_http_status(:success)
            expect(InvoicesQuery).to have_received(:call).with(hash_including(pagination: {page: 1, limit: 50}))
          end
        end
      end

      context "without authorization header" do
        subject { get("/api/v1/invoices", params: {per_page: 1_000_000_000}) }

        it "returns an unauthorized error" do
          subject

          expect(response).to have_http_status(:unauthorized)
        end
      end
    end

    context "with unknown params" do
      before do
        allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
        create(:invoice, :draft, customer:, organization:)
        create(:invoice, customer:, organization:)
      end

      it "ignores unknown params for caching" do
        # First request populates the cache
        travel_to(Time.zone.parse("2026-12-15T10:00:00Z"))
        get_with_token(organization, "/api/v1/invoices", page: 1, per_page: 1)
        expect(json[:meta]).to include(total_count: 2, total_count_cached_at: "2026-12-15T10:00:00Z")

        # Add a third invoice
        create(:invoice, customer:, organization:)

        # Request with unknown param should return cached count (2), not fresh count (3)
        travel(1.minute)
        get_with_token(organization, "/api/v1/invoices", page: 1, per_page: 1, unknown_param: "value")
        expect(json[:meta]).to include(total_count: 2, total_count_cached_at: "2026-12-15T10:00:00Z")
      end
    end

    context "with a customer filter after the organization's count is cached", cache: :memory do
      before do
        create_list(:invoice, 2, customer: create(:customer, organization:), organization:)
        create(:invoice, customer:, organization:)
        get_with_token(organization, "/api/v1/invoices", page: 1, per_page: 1)
      end

      it "counts the customer's invoices apart" do
        get_with_token(organization, "/api/v1/invoices", page: 1, per_page: 1, external_customer_id: customer.external_id)

        expect(json[:meta][:total_count]).to eq(1)
      end
    end
  end

  describe "PUT /api/v1/invoices/:id/refresh" do
    subject { put_with_token(organization, "/api/v1/invoices/#{invoice_id}/refresh") }

    let(:invoice) { create(:invoice, customer:, organization:) }
    let(:invoice_id) { invoice.id }

    context "when invoice does not exist" do
      let(:invoice_id) { SecureRandom.uuid }

      it "returns a not found error" do
        subject
        expect(response).to have_http_status(:not_found)
      end
    end

    context "when invoice is draft" do
      let(:invoice) { create(:invoice, :draft, customer:, organization:) }

      include_examples "requires API permission", "invoice", "write"

      it "updates the invoice" do
        expect { subject }.to change { invoice.reload.updated_at }
      end

      it "returns the invoice" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:invoice][:lago_id]).to eq(invoice.id)
      end
    end

    context "when invoice is finalized" do
      let(:invoice) { create(:invoice, customer:, organization:) }

      it "does not update the invoice" do
        expect { subject }.not_to change { invoice.reload.updated_at }
      end

      it "returns the invoice" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:invoice][:lago_id]).to eq(invoice.id)
      end
    end
  end

  describe "PUT /api/v1/invoices/:id/finalize" do
    subject { put_with_token(organization, "/api/v1/invoices/#{invoice_id}/finalize") }

    let(:invoice) { create(:invoice, :draft, customer:, organization:) }
    let(:invoice_id) { invoice.id }

    context "when invoice does not exist" do
      let(:invoice_id) { SecureRandom.uuid }

      it "returns a not found error" do
        subject
        expect(response).to have_http_status(:not_found)
      end
    end

    context "when invoice is not draft" do
      let(:invoice) { create(:invoice, customer:, status: :finalized, organization:) }

      it "returns a not found error" do
        subject
        expect(response).to have_http_status(:not_found)
      end
    end

    context "when invoice is draft" do
      include_examples "requires API permission", "invoice", "write"

      it "finalizes the invoice" do
        expect { subject }.to change { invoice.reload.status }.from("draft").to("finalized")
      end

      it "returns the invoice" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:invoice][:lago_id]).to eq(invoice.id)
      end
    end
  end

  describe "POST /api/v1/invoices/:id/void" do
    subject { post_with_token(organization, "/api/v1/invoices/#{invoice_id}/void", params) }

    let!(:invoice) { create(:invoice, status:, payment_status:, customer:, organization:) }
    let(:invoice_id) { invoice.id }
    let(:status) { :finalized }
    let(:payment_status) { :pending }
    let(:params) { {} }

    context "when invoice does not exist" do
      let(:invoice_id) { SecureRandom.uuid }

      it "returns a not found error" do
        subject
        expect(response).to have_http_status(:not_found)
      end
    end

    context "when invoice is draft" do
      let(:status) { :draft }

      it "returns a method not allowed error" do
        subject
        expect(response).to have_http_status(:method_not_allowed)
      end
    end

    context "when invoice is voided" do
      let(:status) { :voided }

      it "returns a method not allowed error" do
        subject
        expect(response).to have_http_status(:method_not_allowed)
      end
    end

    context "when invoice is finalized" do
      let(:status) { :finalized }

      context "when the payment status is succeeded" do
        let(:payment_status) { :succeeded }

        it "voids the invoice" do
          expect { subject }.to change { invoice.reload.status }.from("finalized").to("voided")
        end
      end

      context "when the payment status is not succeeded" do
        let(:payment_status) { [:pending, :failed].sample }

        include_examples "requires API permission", "invoice", "write"

        it "voids the invoice" do
          expect { subject }.to change { invoice.reload.status }.from("finalized").to("voided")
        end

        it "returns the invoice" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:invoice][:lago_id]).to eq(invoice.id)
        end
      end
    end

    context "when passing credit note parameters", :premium do
      let(:credit_amount) { 0 }
      let(:refund_amount) { 0 }
      let(:params) { {generate_credit_note: true, credit_amount: credit_amount, refund_amount: refund_amount} }

      it "calls the void service with all parameters" do
        allow(Invoices::VoidService).to receive(:call).with(
          invoice: instance_of(Invoice),
          params: hash_including(
            generate_credit_note: true,
            credit_amount: credit_amount,
            refund_amount: refund_amount
          )
        ).and_call_original

        subject

        expect(Invoices::VoidService).to have_received(:call).with(
          invoice: instance_of(Invoice),
          params: hash_including(
            generate_credit_note: true,
            credit_amount: credit_amount,
            refund_amount: refund_amount
          )
        )
        expect(response).to have_http_status(:success)
        expect(json[:invoice][:lago_id]).to eq(invoice.id)
        expect(json[:invoice][:status]).to eq("voided")
        expect(json[:invoice][:voided_at]).not_to be_nil
      end

      context "when the credit note void fails" do
        let(:invoice) do
          create(
            :invoice,
            status:,
            payment_status:,
            customer:,
            organization:,
            fees_amount_cents: 100,
            sub_total_excluding_taxes_amount_cents: 100,
            sub_total_including_taxes_amount_cents: 100,
            total_amount_cents: 100
          )
        end

        before do
          create(:fee, invoice:, amount_cents: 100, precise_amount_cents: 100, taxes_amount_cents: 0, taxes_precise_amount_cents: 0)
          allow(CreditNotes::VoidService).to receive(:call)
            .and_return(CreditNotes::VoidService::Result.new.not_allowed_failure!(code: "no_voidable_amount"))
        end

        it "returns a method not allowed error and keeps the invoice finalized" do
          subject

          expect(response).to have_http_status(:method_not_allowed)
          expect(json).to eq(status: 405, error: "Method Not Allowed", code: "no_voidable_amount")
          expect(invoice.reload).to be_finalized
          expect(invoice.credit_notes).to be_empty
        end
      end
    end
  end

  describe "DELETE /api/v1/invoices/:id" do
    subject { delete_with_token(organization, "/api/v1/invoices/#{invoice_id}") }

    let(:invoice) { create(:invoice, status:, customer:, organization:) }
    let(:invoice_id) { invoice.id }
    let(:status) { :draft }

    before { invoice }

    include_examples "requires API permission", "invoice", "write"

    context "when the invoice is a draft" do
      it "marks the invoice as deleted" do
        expect { subject }.to change { invoice.reload.status }.from("draft").to("deleted")
      end

      it "returns the deleted invoice" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:invoice][:lago_id]).to eq(invoice.id)
        expect(json[:invoice][:status]).to eq("deleted")
      end
    end

    context "when the invoice does not exist" do
      let(:invoice_id) { SecureRandom.uuid }

      it "returns a not found error" do
        subject
        expect(response).to have_http_status(:not_found)
      end
    end

    context "when the invoice is not a draft" do
      let(:status) { :finalized }

      it "returns a method not allowed error" do
        subject

        expect(response).to have_http_status(:method_not_allowed)
        expect(json[:code]).to eq("not_deletable")
      end
    end

    context "when the invoice is already deleted" do
      let(:status) { :deleted }

      it "returns a not found error" do
        subject
        expect(response).to have_http_status(:not_found)
      end
    end

    context "when invoices belongs to another organization" do
      let(:invoice) { create(:invoice, status: :draft) }

      it "returns not found" do
        subject
        expect(response).to have_http_status(:not_found)
      end
    end
  end

  describe "POST /api/v1/invoices/:id/lose_dispute" do
    subject { post_with_token(organization, "/api/v1/invoices/#{invoice_id}/lose_dispute") }

    let(:invoice) { create(:invoice, status:, customer:, organization:) }
    let(:invoice_id) { invoice.id }
    let(:status) { :draft }

    context "when invoice does not exist" do
      let(:invoice_id) { SecureRandom.uuid }

      it "returns not found error" do
        subject
        expect(response).to have_http_status(:not_found)
      end
    end

    context "when invoice exists" do
      let(:invoice) { create(:invoice, customer:, organization:, status:) }

      context "when invoice is finalized" do
        let(:status) { :finalized }

        include_examples "requires API permission", "invoice", "write"

        it "marks the dispute as lost" do
          expect { subject }.to change { invoice.reload.payment_dispute_lost_at }.from(nil)
        end

        it "returns the invoice" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:invoice][:lago_id]).to eq(invoice.id)
        end
      end

      context "when invoice is voided" do
        let(:status) { :voided }

        it "marks the dispute as lost" do
          expect { subject }.to change { invoice.reload.payment_dispute_lost_at }.from(nil)
        end

        it "returns the invoice" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:invoice][:lago_id]).to eq(invoice.id)
        end
      end

      context "when invoice is draft" do
        let(:status) { :draft }

        it "returns method not allowed error" do
          subject
          expect(response).to have_http_status(:method_not_allowed)
        end
      end

      context "when invoice is generating" do
        let(:status) { :generating }

        it "returns not found error" do
          subject
          expect(response).to have_http_status(:not_found)
        end
      end
    end
  end

  describe "POST /api/v1/invoices/:id/download_pdf" do
    ["download", "download_pdf"].each do |route|
      subject { post_with_token(organization, "/api/v1/invoices/#{invoice_id}/#{route}") }

      let(:invoice) { create(:invoice, customer:, organization:, status: invoice_status) }
      let(:invoice_status) { :finalized }
      let(:invoice_id) { invoice.id }

      include_examples "requires API permission", "invoice", "write"

      context "with /#{route}" do
        context "without generated pdf" do
          it "calls generate pdf async" do
            subject

            expect(Invoices::GeneratePdfJob).to have_been_enqueued
          end
        end

        context "when generated pdf" do
          before do
            invoice.file.attach(
              io: StringIO.new(File.read(Rails.root.join("spec/fixtures/blank.pdf"))),
              filename: "invoice.pdf",
              content_type: "application/pdf"
            )
          end

          it "does not regenerate" do
            subject

            expect(Invoices::GeneratePdfJob).not_to have_been_enqueued
          end
        end

        context "when invoice is draft" do
          let(:invoice_status) { :draft }

          it "returns not found" do
            subject
            expect(response).to have_http_status(:not_found)
          end
        end
      end
    end
  end

  describe "POST /api/v1/invoices/:id/download_xml" do
    subject { post_with_token(organization, "/api/v1/invoices/#{invoice_id}/download_xml") }

    let(:invoice) { create(:invoice, customer:, organization:, status: invoice_status) }
    let(:invoice_status) { :finalized }
    let(:invoice_id) { invoice.id }

    include_examples "requires API permission", "invoice", "write"

    context "without generated pdf" do
      it "calls generate pdf async" do
        subject

        expect(Invoices::GenerateXmlJob).to have_been_enqueued
      end
    end

    context "with generated pdf" do
      before do
        invoice.xml_file.attach(
          io: StringIO.new(File.read(Rails.root.join("spec/fixtures/blank.xml"))),
          filename: "invoice.xml",
          content_type: "application/xml"
        )
      end

      it "does not regenerate" do
        subject

        expect(Invoices::GenerateXmlJob).not_to have_been_enqueued
      end
    end

    context "when invoice is draft" do
      let(:invoice_status) { :draft }

      it "returns not found" do
        subject
        expect(response).to have_http_status(:not_found)
      end
    end
  end

  describe "POST /api/v1/invoices/:id/retry_payment" do
    subject { post_with_token(organization, "/api/v1/invoices/#{invoice_id}/retry_payment", payment_params) }

    let(:payment_params) { {} }
    let(:invoice) { create(:invoice, customer:, organization:) }
    let(:invoice_id) { invoice.id }

    before do
      allow(Invoices::Payments::RetryService).to receive(:call).and_return(Invoices::Payments::RetryService::Result.new)
    end

    include_examples "requires API permission", "invoice", "write"

    it "calls retry service" do
      subject

      expect(response).to have_http_status(:success)
      expect(Invoices::Payments::RetryService).to have_received(:call).with(hash_including(invoice:))
    end

    context "with payment method" do
      let(:payment_params) do
        {
          payment_method: {
            payment_method_type: "manual"
          }
        }
      end

      it "calls retry service" do
        subject

        expect(response).to have_http_status(:success)
        expect(Invoices::Payments::RetryService).to have_received(:call).with(hash_including(invoice:))
      end
    end

    context "when invoice does not exist" do
      let(:invoice_id) { SecureRandom.uuid }

      it "returns not found" do
        subject
        expect(response).to have_http_status(:not_found)
      end
    end

    context "when invoices belongs to an other organization" do
      let(:invoice) { create(:invoice) }

      it "returns not found" do
        subject

        expect(response).to have_http_status(:not_found)
      end
    end
  end

  describe "POST /api/v1/invoices/:id/retry" do
    subject { post_with_token(organization, "/api/v1/invoices/#{invoice_id}/retry") }

    let!(:invoice) { create(:invoice, customer:, organization:) }
    let(:invoice_id) { invoice.id }
    let(:result) { Invoices::RetryService::Result.new }

    before do
      result.invoice = invoice

      allow(Invoices::RetryService).to receive(:call).and_return(result)
    end

    include_examples "requires API permission", "invoice", "write"

    it "calls retry service" do
      subject

      expect(response).to have_http_status(:success)
      expect(Invoices::RetryService).to have_received(:call).with(invoice:)
    end

    context "when invoice does not exist" do
      let(:invoice_id) { SecureRandom.uuid }

      it "returns not found" do
        subject
        expect(response).to have_http_status(:not_found)
      end
    end

    context "when invoices belongs to an other organization" do
      let(:invoice) { create(:invoice) }

      it "returns not found" do
        subject

        expect(response).to have_http_status(:not_found)
      end
    end
  end

  describe "PUT /api/v1/invoices/:id/sync_salesforce_id" do
    subject { put_with_token(organization, "/api/v1/invoices/#{invoice_id}/sync_salesforce_id") }

    let!(:invoice) { create(:invoice, customer:, organization:) }
    let(:invoice_id) { invoice.id }
    let(:result) { Invoices::SyncSalesforceIdService::Result.new }

    before do
      result.invoice = invoice
      allow(Invoices::SyncSalesforceIdService).to receive(:call).and_return(result)
    end

    context "when invoice exists" do
      include_examples "requires API permission", "invoice", "write"

      it "calls sync salesforce id service" do
        subject

        expect(response).to have_http_status(:success)
        expect(Invoices::SyncSalesforceIdService).to have_received(:call)
      end
    end

    context "when invoice does not exist" do
      let(:invoice_id) { SecureRandom.uuid }

      it "returns not found" do
        subject
        expect(response).to have_http_status(:not_found)
      end
    end
  end

  describe "POST /api/v1/invoices/:id/payment_url" do
    subject { post_with_token(organization, "/api/v1/invoices/#{invoice_id}/payment_url") }

    let!(:invoice) { create(:invoice, customer:, organization:) }
    let(:invoice_id) { invoice.id }
    let(:organization) { create(:organization) }
    let(:stripe_provider) { create(:stripe_provider, organization:, code:) }
    let(:customer) { create(:customer, organization:, payment_provider_code: code) }
    let(:code) { "stripe_1" }

    before do
      create(
        :stripe_customer,
        customer_id: customer.id,
        payment_provider: stripe_provider
      )

      customer.update!(payment_provider: "stripe")

      allow(::Stripe::Checkout::Session).to receive(:create)
        .and_return({"url" => "https://example.com"})
    end

    context "when invoice exists" do
      include_examples "requires API permission", "invoice", "write"

      it "returns the generated payment url" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:invoice_payment_details][:payment_url]).to eq("https://example.com")
      end
    end

    context "when invoice does not exist" do
      let(:invoice_id) { SecureRandom.uuid }

      it "returns not found" do
        subject
        expect(response).to have_http_status(:not_found)
      end
    end
  end

  describe "POST /api/v1/invoices/:id/x402_payment_url", :premium do
    subject { post_with_token(organization, "/api/v1/invoices/#{invoice_id}/x402_payment_url", params) }

    let(:organization) { create(:organization, feature_flags: ["x402_payments"]) }
    let(:invoice) { create(:invoice, customer:, organization:, currency: "USD", total_amount_cents: 1_000) }
    let(:invoice_id) { invoice.id }
    let(:connection) { create(:x402_connection, organization:) }
    let(:params) { {connection_code: connection.code} }

    before { create(:wallet, customer:, currency: "USD", x402_enabled: true) }

    include_examples "requires API permission", "invoice", "write"

    it "returns the payment url bound to the connection" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:invoice_x402_payment_details]).to eq(
        lago_invoice_id: invoice.id,
        x402_connection_code: connection.code,
        x402_payment_url: invoice.reload.x402_payment_url
      )
    end

    context "without x402 payments" do
      let(:organization) { create(:organization) }

      it "answers 403" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json[:code]).to eq("feature_unavailable")
      end

      context "with an unknown invoice" do
        let(:invoice_id) { SecureRandom.uuid }

        it "answers 403" do
          subject

          expect(response).to have_http_status(:forbidden)
          expect(json[:code]).to eq("feature_unavailable")
        end
      end
    end

    context "without premium", premium: false do
      let(:invoice_id) { SecureRandom.uuid }

      it "answers 403" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json[:code]).to eq("feature_unavailable")
      end
    end

    context "with an invoice of another organization" do
      let(:invoice) { create(:invoice, currency: "USD", total_amount_cents: 1_000) }

      it "answers 404" do
        subject

        expect(response).to be_not_found_error("invoice")
      end
    end

    context "with an open credit invoice" do
      let(:invoice) { create(:invoice, :open, :credit, customer:, organization:, currency: "USD", total_amount_cents: 1_000) }

      it "answers 404" do
        subject

        expect(response).to be_not_found_error("invoice")
      end
    end

    context "without a connection code" do
      let(:params) { {} }

      it "answers 422 on connection_code" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:error_details]).to eq(connection_code: ["value_is_mandatory"])
      end
    end

    context "with an unknown connection code" do
      let(:params) { {connection_code: "unknown"} }

      it "answers 404" do
        subject

        expect(response).to be_not_found_error("connection")
      end
    end

    context "with a non-USD invoice" do
      let(:invoice) { create(:invoice, customer:, organization:, currency: "EUR", total_amount_cents: 1_000) }

      it "answers 422 naming the currency rule" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json[:error_details]).to eq(base: ["invoice_currency_not_supported"])
      end
    end
  end

  describe "POST /api/v1/invoices/preview", :premium do
    subject { post_with_token(organization, "/api/v1/invoices/preview", preview_params) }

    let(:plan) { create(:plan, organization:) }
    let(:preview_params) do
      {
        customer: {
          name: "test 1",
          currency: "EUR",
          tax_identification_number: "123456789"
        },
        plan_code: plan.code,
        billing_time: "anniversary"
      }
    end

    before { organization.update!(premium_integrations: ["preview"]) }

    it "creates a preview invoice" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:invoice]).to include(
        billing_entity_code: organization.default_billing_entity.code,
        invoice_type: "subscription",
        fees_amount_cents: 100,
        taxes_amount_cents: 20,
        total_amount_cents: 120,
        currency: "EUR"
      )
    end

    context "with a payment_term for the new subscription" do
      before { preview_params[:payment_term] = {term_type: "net_end_of_month", days: 2} }

      it "previews the invoice with that term" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:invoice][:payment_term]).to eq(term_type: "net_end_of_month", days: 2)
      end

      context "when the payment_term is invalid" do
        before { preview_params[:payment_term] = {term_type: "net"} }

        it "returns a validation error" do
          subject

          expect(response).to have_http_status(:unprocessable_entity)
          expect(json[:error_details][:payment_term]).to eq(["invalid_days"])
        end
      end
    end

    context "with connections for the new subscription" do
      let(:customer) { create(:customer, organization:, currency: "EUR") }
      let(:gocardless) { create(:gocardless_customer, customer:, code: "gocardless_eu") }
      let(:xero) { create(:xero_customer, customer:, is_default: true) }

      before do
        organization.enable_feature_flag!(:multi_connection)
        create(:stripe_customer, customer:, code: "stripe_us", is_default: true)
        gocardless
        xero

        preview_params[:customer] = {external_id: customer.external_id}
        preview_params[:connections] = {payment: {code: "gocardless_eu"}, tax: {behavior: "skip"}}
      end

      it "previews the subscription with those connections" do
        expect { subject }.not_to change(BillingObjectConnection, :count)

        expect(response).to have_http_status(:success)
        expect(json[:invoice][:subscriptions].first[:connections]).to eq(
          payment: {behavior: "specific", code: "gocardless_eu"},
          tax: {behavior: "skip", code: nil},
          accounting: {behavior: "inherit", code: xero.code},
          crm: {behavior: "inherit", code: nil}
        )
      end

      context "when a connection code is unknown" do
        before { preview_params[:connections] = {payment: {code: "unknown"}} }

        it "returns a validation error" do
          subject

          expect(response).to have_http_status(:unprocessable_entity)
          expect(json[:error_details][:connections]).to eq(["connection_not_found"])
        end
      end

      context "when the multi_connection flag is disabled" do
        before { organization.disable_feature_flag!(:multi_connection) }

        it "returns a forbidden error" do
          subject

          expect(response).to have_http_status(:forbidden)
          expect(json[:code]).to eq("feature_unavailable")
        end
      end
    end

    context "with exact time" do
      let(:timestamp) { Time.zone.parse("15 Mar 2024") }

      it "creates a preview invoice" do
        travel_to(timestamp) do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:invoice]).to include(
            billing_entity_code: organization.default_billing_entity.code,
            invoice_type: "subscription",
            issuing_date: "2024-04-15",
            fees_amount_cents: 100,
            taxes_amount_cents: 20,
            total_amount_cents: 120,
            currency: "EUR"
          )
        end
      end
    end

    context "when plan has fixed charges" do
      let(:fixed_charge) { create(:fixed_charge, plan:, units: 2, charge_model: "standard", properties: {amount: "10"}) }

      before { fixed_charge }

      it "creates a preview invoice with fixed charges" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:invoice]).to include(
          fees_amount_cents: 2100,
          taxes_amount_cents: 420,
          total_amount_cents: 2520,
          currency: "EUR"
        )
        expect(json[:invoice][:fees]).to include(
          hash_including(
            item: hash_including(
              type: "fixed_charge"
            ),
            amount_cents: 2000,
            units: "2.0"
          )
        )
      end
    end

    context "with an invoiceable recurring pay-in-advance charge" do
      let(:timestamp) { Time.zone.parse("2024-03-15") }
      let(:customer) { create(:customer, organization:) }
      let(:billing_time) { "calendar" }
      let(:subscription) do
        create(
          :subscription,
          customer:,
          plan:,
          billing_time:,
          subscription_at: Time.zone.parse("2024-02-10"),
          started_at: Time.zone.parse("2024-02-10")
        )
      end
      let(:billable_metric) { create(:sum_billable_metric, :recurring, organization:) }
      let(:preview_params) do
        {
          customer: {external_id: customer.external_id},
          subscriptions: {external_ids: [subscription.external_id]}
        }
      end
      let(:expected_from_date) { "2024-04-01T00:00:00+00:00" }
      let(:expected_to_date) { "2024-04-30T23:59:59+00:00" }

      before do
        create(:standard_charge, plan:, billable_metric:, pay_in_advance: true, invoiceable: true, properties: {amount: "1"})
        create(:event, organization:, customer:, subscription:, code: billable_metric.code, timestamp: timestamp - 1.day, properties: {item_id: "3"})
      end

      shared_examples "a preview with pay-in-advance date boundaries" do
        it "serializes the charge's upcoming period without saving an invoice", transaction: false do
          travel_to(timestamp) do
            expect { subject }.not_to change(Invoice, :count)

            expect(response).to have_http_status(:success)
            charge_fee = json[:invoice][:fees].find { |fee| fee[:item][:type] == "charge" }
            expect(charge_fee).to include(
              amount_cents: 300,
              from_date: expected_from_date,
              to_date: expected_to_date
            )
          end
        end
      end

      include_examples "a preview with pay-in-advance date boundaries"

      context "with anniversary billing" do
        let(:billing_time) { "anniversary" }
        let(:expected_from_date) { "2024-04-10T00:00:00+00:00" }
        let(:expected_to_date) { "2024-05-09T23:59:59+00:00" }

        include_examples "a preview with pay-in-advance date boundaries"
      end
    end

    context "when sending billing_entity_code" do
      let(:billing_entity) { create(:billing_entity, organization:) }
      let(:applied_tax) { create(:billing_entity_applied_tax, billing_entity:, tax:) }
      let(:preview_params) do
        {
          customer: {
            name: "test 1",
            currency: "EUR",
            tax_identification_number: "123456789"
          },
          plan_code: plan.code,
          billing_time: "anniversary",
          billing_entity_code: billing_entity.code
        }
      end

      before { applied_tax }

      it "creates a preview invoice" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:invoice]).to include(
          billing_entity_code: billing_entity.code,
          invoice_type: "subscription",
          fees_amount_cents: 100,
          taxes_amount_cents: 20,
          total_amount_cents: 120,
          currency: "EUR"
        )
      end

      context "when billing entity does not exist" do
        let(:preview_params) do
          {
            customer: {
              name: "test 1",
              currency: "EUR",
              tax_identification_number: "123456789"
            },
            plan_code: plan.code,
            billing_time: "anniversary",
            billing_entity_code: SecureRandom.uuid
          }
        end

        it "returns a not found error" do
          subject

          expect(response).to have_http_status(:not_found)
        end
      end

      context "when previewing a new subscription for an existing customer with multi_entity_billing enabled" do
        let(:existing_customer) { create(:customer, organization:, currency: "EUR") }
        let(:preview_params) do
          {
            customer: {external_id: existing_customer.external_id},
            plan_code: plan.code,
            billing_time: "anniversary",
            billing_entity_code: billing_entity.code
          }
        end

        it "creates a preview invoice under the requested billing entity" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:invoice]).to include(
            billing_entity_code: billing_entity.code,
            invoice_type: "subscription"
          )
        end
      end

      context "when previewing for an anonymous customer with multi_entity_billing enabled" do
        let(:preview_params) do
          {
            customer: {
              name: "test 1",
              currency: "EUR",
              tax_identification_number: "123456789"
            },
            plan_code: plan.code,
            billing_time: "anniversary",
            billing_entity_code: billing_entity.code
          }
        end

        it "stamps the invoice with the requested billing entity" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:invoice]).to include(
            billing_entity_code: billing_entity.code,
            invoice_type: "subscription"
          )
        end
      end
    end

    context "when subscriptions are persisted" do
      let(:customer) { create(:customer, organization:, external_id: "123456789") }
      let(:subscription1) { create(:subscription, customer:, billing_time: "anniversary", subscription_at: Time.current) }
      let(:subscription2) { create(:subscription, customer:, billing_time: "anniversary", subscription_at: Time.current) }
      let(:preview_params) do
        {
          customer: {
            external_id: "123456789"
          },
          subscriptions: {
            external_ids: [subscription1.external_id, subscription2.external_id]
          }
        }
      end

      it "creates a preview invoice" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:invoice]).to include(
          invoice_type: "subscription",
          fees_amount_cents: 200,
          taxes_amount_cents: 40,
          total_amount_cents: 240,
          currency: "EUR"
        )
      end

      context "with exact time" do
        let(:timestamp) { Time.zone.parse("15 Mar 2024") }
        let(:subscription1) do
          create(
            :subscription,
            customer:,
            billing_time: "anniversary",
            subscription_at: timestamp - 1.month - 5.days,
            started_at: timestamp - 1.month - 5.days
          )
        end
        let(:subscription2) do
          create(
            :subscription,
            customer:,
            billing_time: "anniversary",
            subscription_at: timestamp - 1.month - 5.days,
            started_at: timestamp - 1.month - 5.days
          )
        end

        it "creates a preview invoice" do
          travel_to(timestamp) do
            subject

            expect(response).to have_http_status(:success)
            expect(json[:invoice]).to include(
              invoice_type: "subscription",
              issuing_date: "2024-04-10",
              fees_amount_cents: 200,
              taxes_amount_cents: 40,
              total_amount_cents: 240,
              currency: "EUR"
            )
          end
        end
      end

      context "when subscription's plan has fixed charges" do
        let(:fixed_charge) { create(:fixed_charge, plan: subscription1.plan, units: 2, charge_model: "standard", properties: {amount: "10"}) }
        let(:fixed_charge_event) { create(:fixed_charge_event, subscription: subscription1, fixed_charge:, units: 2) }

        before { fixed_charge_event }

        it "creates a preview invoice with fixed charges" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:invoice]).to include(
            fees_amount_cents: 2200,
            taxes_amount_cents: 440,
            total_amount_cents: 2640,
            currency: "EUR"
          )
          expect(json[:invoice][:fees]).to include(
            hash_including(
              item: hash_including(
                type: "fixed_charge"
              ),
              amount_cents: 2000,
              units: "2.0"
            )
          )
        end
      end
    end

    context "when subscriptions are persisted but only one belongs to the customer" do
      let(:customer) { create(:customer, organization:, external_id: "123456789") }
      let(:subscription1) { create(:subscription, billing_time: "anniversary", subscription_at: Time.current) }
      let(:subscription2) { create(:subscription, customer:, billing_time: "anniversary", subscription_at: Time.current) }
      let(:preview_params) do
        {
          customer: {
            external_id: "123456789"
          },
          subscriptions: {
            external_ids: [subscription1.external_id, subscription2.external_id]
          }
        }
      end

      it "creates a preview invoice" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:invoice]).to include(
          invoice_type: "subscription",
          fees_amount_cents: 100,
          taxes_amount_cents: 20,
          total_amount_cents: 120,
          currency: "EUR"
        )
      end
    end

    context "when subscriptions do not belong to the customer" do
      let(:customer) { create(:customer, organization:, external_id: "123456789") }
      let(:subscription1) { create(:subscription, billing_time: "anniversary", subscription_at: Time.current) }
      let(:subscription2) { create(:subscription, billing_time: "anniversary", subscription_at: Time.current) }
      let(:preview_params) do
        {
          customer: {
            external_id: "123456789"
          },
          subscriptions: {
            external_ids: [subscription1.external_id, subscription2.external_id]
          }
        }
      end

      it "returns a not found error" do
        subject
        expect(response).to have_http_status(:not_found)
      end
    end

    context "when customer does not exist" do
      let(:preview_params) do
        {
          customer: {
            external_id: "unknown"
          },
          plan_code: plan.code
        }
      end

      it "returns a not found error" do
        subject
        expect(response).to have_http_status(:not_found)
      end
    end

    context "when coupons have invalid type" do
      let(:preview_params) do
        {
          coupons: {
            code: "unknown"
          }
        }
      end

      it "returns a bad request error" do
        subject
        expect(response).to have_http_status(:bad_request)
        expect(json[:error]).to eq "coupons_must_be_an_array"
      end
    end

    context "when subscriptions have invalid type" do
      let(:preview_params) do
        {
          subscriptions: []
        }
      end

      it "returns a bad request error" do
        subject
        expect(response).to have_http_status(:bad_request)
        expect(json[:error]).to eq "subscriptions_must_be_an_object"
      end
    end

    context "with pending subscription starting in the future" do
      let(:timestamp) { Time.zone.parse("15 Mar 2024") }
      let(:future_start) { Time.zone.parse("1 Apr 2024") }
      let(:customer) { create(:customer, organization:, external_id: "pending_customer") }
      let(:plan) { create(:plan, organization:, interval: "monthly", pay_in_advance: false) }
      let(:pending_subscription) do
        create(
          :subscription,
          customer:,
          plan:,
          status: :pending,
          subscription_at: future_start,
          billing_time: "calendar"
        )
      end
      let(:preview_params) do
        {
          customer: {
            external_id: customer.external_id
          },
          subscriptions: {
            external_ids: [pending_subscription.external_id]
          }
        }
      end

      before { pending_subscription }

      it "creates preview invoice for pending subscription with arrears billing" do
        travel_to(timestamp) do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:invoice]).to include(
            invoice_type: "subscription",
            issuing_date: "2024-05-01",
            fees_amount_cents: 100,
            taxes_amount_cents: 20,
            total_amount_cents: 120
          )
        end
      end

      context "with in advance billing" do
        let(:plan) { create(:plan, organization:, interval: "monthly", pay_in_advance: true) }

        it "creates preview invoice for pending subscription" do
          travel_to(timestamp) do
            subject

            expect(response).to have_http_status(:success)
            expect(json[:invoice]).to include(
              invoice_type: "subscription",
              issuing_date: "2024-04-01",
              fees_amount_cents: 100,
              taxes_amount_cents: 20,
              total_amount_cents: 120
            )
          end
        end
      end

      context "with anniversary billing" do
        let(:future_start) { Time.zone.parse("8 Apr 2024") }
        let(:plan) { create(:plan, organization:, interval: "monthly", pay_in_advance: true) }
        let(:pending_subscription) do
          create(
            :subscription,
            customer:,
            plan:,
            status: :pending,
            subscription_at: future_start,
            billing_time: "anniversary"
          )
        end

        it "creates preview invoice for pending subscription" do
          travel_to(timestamp) do
            subject

            expect(response).to have_http_status(:success)
            expect(json[:invoice]).to include(
              invoice_type: "subscription",
              issuing_date: "2024-04-08",
              fees_amount_cents: 100,
              taxes_amount_cents: 20,
              total_amount_cents: 120
            )
          end
        end
      end
    end

    context "with several subscriptions including pending ones starting in the future" do
      let(:customer) { create(:customer, organization:) }
      let(:active_plan) { create(:plan, organization:, interval: "monthly", pay_in_advance: true, amount_cents: 10_000) }
      let(:pending_plan) do
        create(:plan, organization:, interval: "monthly", pay_in_advance: pending_pay_in_advance, amount_cents: 300_000)
      end
      let(:pending_pay_in_advance) { true }
      let(:active_subscription) do
        create(
          :subscription,
          customer:,
          plan: active_plan,
          billing_time: "calendar",
          started_at: Time.zone.parse("2026-10-01"),
          subscription_at: Time.zone.parse("2026-10-01"),
          created_at: Time.zone.parse("2026-10-01")
        )
      end
      let(:pending_subscription) do
        create(
          :subscription,
          :pending,
          customer:,
          plan: pending_plan,
          billing_time: "calendar",
          subscription_at: Time.zone.parse("2026-12-01")
        )
      end
      let(:preview_params) do
        {
          customer: {external_id: customer.external_id},
          subscriptions: {external_ids:}
        }
      end

      around { |example| travel_to(Time.zone.parse("2026-11-24T10:00:00Z")) { example.run } }

      def subscription_fees
        json[:invoice][:fees]
          .select { |fee| fee[:item][:type] == "subscription" }
          .map { |fee| [fee[:external_subscription_id], fee[:amount_cents], fee[:from_date], fee[:to_date]] }
      end

      context "with an active and a pending subscription" do
        let(:external_ids) { [pending_subscription.external_id, active_subscription.external_id] }

        it "previews the fees of both subscriptions" do
          subject

          expect(response).to have_http_status(:success)
          expect(subscription_fees).to match_array(
            [
              [active_subscription.external_id, 10_000, "2026-12-01T00:00:00+00:00", "2026-12-31T23:59:59+00:00"],
              [pending_subscription.external_id, 300_000, "2026-12-01T00:00:00+00:00", "2026-12-31T23:59:59+00:00"]
            ]
          )
          expect(json[:invoice]).to include(
            fees_amount_cents: 310_000, # 10_000 (active) + 300_000 (pending)
            issuing_date: "2026-12-01"
          )
        end
      end

      context "with two pending subscriptions" do
        let(:other_plan) { create(:plan, organization:, interval: "monthly", pay_in_advance: true, amount_cents: 5_000) }
        let(:other_pending_subscription) do
          create(
            :subscription,
            :pending,
            customer:,
            plan: other_plan,
            billing_time: "calendar",
            subscription_at: Time.zone.parse("2026-12-01")
          )
        end
        let(:external_ids) { [pending_subscription.external_id, other_pending_subscription.external_id] }

        it "previews the fees of both subscriptions and keeps them pending" do
          subject

          expect(response).to have_http_status(:success)
          expect(subscription_fees).to match_array(
            [
              [pending_subscription.external_id, 300_000, "2026-12-01T00:00:00+00:00", "2026-12-31T23:59:59+00:00"],
              [other_pending_subscription.external_id, 5_000, "2026-12-01T00:00:00+00:00", "2026-12-31T23:59:59+00:00"]
            ]
          )
          expect(json[:invoice]).to include(
            fees_amount_cents: 305_000, # 300_000 + 5_000
            issuing_date: "2026-12-01"
          )
          expect([pending_subscription.reload, other_pending_subscription.reload])
            .to all(have_attributes(status: "pending", started_at: nil))
        end
      end

      context "with two pay in arrears pending subscriptions" do
        let(:arrears_plan) { create(:plan, organization:, interval: "monthly", pay_in_advance: false, amount_cents: 5_000) }
        let(:first_arrears_subscription) do
          create(
            :subscription,
            :pending,
            customer:,
            plan: arrears_plan,
            billing_time: "calendar",
            subscription_at: Time.zone.parse("2026-12-01")
          )
        end
        let(:second_arrears_subscription) do
          create(
            :subscription,
            :pending,
            customer:,
            plan: arrears_plan,
            billing_time: "calendar",
            subscription_at: Time.zone.parse("2026-12-01")
          )
        end
        let(:external_ids) { [first_arrears_subscription.external_id, second_arrears_subscription.external_id] }

        it "bills each of them for December on 2027-01-01" do
          subject

          expect(response).to have_http_status(:success)
          expect(subscription_fees).to match_array(
            [
              [first_arrears_subscription.external_id, 5_000, "2026-12-01T00:00:00+00:00", "2026-12-31T23:59:59+00:00"],
              [second_arrears_subscription.external_id, 5_000, "2026-12-01T00:00:00+00:00", "2026-12-31T23:59:59+00:00"]
            ]
          )
          expect(json[:invoice]).to include(
            fees_amount_cents: 10_000, # 5_000 + 5_000
            issuing_date: "2027-01-01" # end of the first period (2026-12-31) + 1 day
          )
        end
      end

      context "with a pay in advance and a pay in arrears pending subscription starting on the same day" do
        let(:arrears_plan) { create(:plan, organization:, interval: "monthly", pay_in_advance: false, amount_cents: 5_000) }
        let(:advance_created_at) { Time.zone.parse("2026-11-24T09:00:00Z") }
        let(:arrears_created_at) { Time.zone.parse("2026-11-24T09:01:00Z") }
        let(:pending_subscription) do
          create(
            :subscription,
            :pending,
            customer:,
            plan: pending_plan,
            billing_time: "calendar",
            subscription_at: Time.zone.parse("2026-12-01"),
            created_at: advance_created_at
          )
        end
        let(:arrears_subscription) do
          create(
            :subscription,
            :pending,
            customer:,
            plan: arrears_plan,
            billing_time: "calendar",
            subscription_at: Time.zone.parse("2026-12-01"),
            created_at: arrears_created_at
          )
        end
        let(:external_ids) { [pending_subscription.external_id, arrears_subscription.external_id] }

        shared_examples "a preview of the pay in advance subscription only" do
          it "bills the pay in advance subscription on its start date and leaves the other out" do
            subject

            expect(response).to have_http_status(:success)
            expect(subscription_fees).to eq(
              [[pending_subscription.external_id, 300_000, "2026-12-01T00:00:00+00:00", "2026-12-31T23:59:59+00:00"]]
            )
            expect(json[:invoice]).to include(fees_amount_cents: 300_000, issuing_date: "2026-12-01")
            expect(json[:invoice][:subscriptions].map { |s| s[:external_id] }).to eq([pending_subscription.external_id])
          end
        end

        context "when the pay in advance subscription comes first" do
          it_behaves_like "a preview of the pay in advance subscription only"
        end

        context "when the pay in arrears subscription comes first" do
          let(:advance_created_at) { Time.zone.parse("2026-11-24T09:01:00Z") }
          let(:arrears_created_at) { Time.zone.parse("2026-11-24T09:00:00Z") }

          it_behaves_like "a preview of the pay in advance subscription only"
        end
      end

      context "with an active subscription and a pay in arrears pending one starting on its billing date" do
        let(:pending_pay_in_advance) { false }
        let(:external_ids) { [active_subscription.external_id, pending_subscription.external_id] }

        it "previews only the fee of the active subscription" do
          subject

          expect(response).to have_http_status(:success)
          expect(subscription_fees).to eq(
            [[active_subscription.external_id, 10_000, "2026-12-01T00:00:00+00:00", "2026-12-31T23:59:59+00:00"]]
          )
          expect(json[:invoice]).to include(fees_amount_cents: 10_000, issuing_date: "2026-12-01")
          expect(json[:invoice][:subscriptions].map { |s| s[:external_id] }).to eq([active_subscription.external_id])
        end
      end

      context "with two pay in advance pending subscriptions starting on different dates" do
        let(:later_plan) { create(:plan, organization:, interval: "monthly", pay_in_advance: true, amount_cents: 5_000) }
        let(:earlier_created_at) { Time.zone.parse("2026-11-24T09:00:00Z") }
        let(:later_created_at) { Time.zone.parse("2026-11-24T09:01:00Z") }
        let(:pending_subscription) do
          create(
            :subscription,
            :pending,
            customer:,
            plan: pending_plan,
            billing_time: "calendar",
            subscription_at: Time.zone.parse("2026-12-01"),
            created_at: earlier_created_at
          )
        end
        let(:later_subscription) do
          create(
            :subscription,
            :pending,
            customer:,
            plan: later_plan,
            billing_time: "calendar",
            subscription_at: Time.zone.parse("2027-01-15"),
            created_at: later_created_at
          )
        end
        let(:external_ids) { [pending_subscription.external_id, later_subscription.external_id] }

        shared_examples "a preview of the earliest subscription only" do
          it "bills the earliest subscription on its start date and leaves the later one out" do
            subject

            expect(response).to have_http_status(:success)
            expect(subscription_fees).to eq(
              [[pending_subscription.external_id, 300_000, "2026-12-01T00:00:00+00:00", "2026-12-31T23:59:59+00:00"]]
            )
            expect(json[:invoice]).to include(fees_amount_cents: 300_000, issuing_date: "2026-12-01")
            expect(json[:invoice][:subscriptions].map { |s| s[:external_id] }).to eq([pending_subscription.external_id])
          end
        end

        context "when the earliest subscription comes first" do
          it_behaves_like "a preview of the earliest subscription only"
        end

        context "when the later subscription comes first" do
          let(:earlier_created_at) { Time.zone.parse("2026-11-24T09:01:00Z") }
          let(:later_created_at) { Time.zone.parse("2026-11-24T09:00:00Z") }

          it_behaves_like "a preview of the earliest subscription only"
        end
      end

      context "with an active subscription that has a scheduled downgrade" do
        let(:downgrade_plan) { create(:plan, organization:, interval: "monthly", pay_in_advance: true, amount_cents: 5_000) }
        let(:downgrade_subscription) do
          create(
            :subscription,
            :pending,
            customer:,
            plan: downgrade_plan,
            billing_time: "calendar",
            external_id: active_subscription.external_id,
            previous_subscription: active_subscription,
            subscription_at: Time.zone.parse("2026-12-01")
          )
        end
        let(:external_ids) { [active_subscription.external_id, pending_subscription.external_id] }

        before { downgrade_subscription }

        shared_examples "a preview of the downgrade only" do
          it "previews only the downgrade lines" do
            subject

            expect(response).to have_http_status(:success)
            expect(subscription_fees).to eq(
              [[active_subscription.external_id, 5_000, "2026-12-01T00:00:00+00:00", "2026-12-31T23:59:59+00:00"]]
            )
            expect(json[:invoice]).to include(fees_amount_cents: 5_000, issuing_date: "2026-12-01")
            expect(json[:invoice][:subscriptions].map { |s| [s[:external_id], s[:plan_code]] }).to match_array(
              [[active_subscription.external_id, active_plan.code], [active_subscription.external_id, downgrade_plan.code]]
            )
          end
        end

        context "with a pay in advance pending subscription starting after the downgrade date" do
          let(:pending_subscription) do
            create(
              :subscription,
              :pending,
              customer:,
              plan: pending_plan,
              billing_time: "calendar",
              subscription_at: Time.zone.parse("2027-01-15")
            )
          end

          it_behaves_like "a preview of the downgrade only"
        end

        context "with a pay in arrears pending subscription starting on the downgrade date" do
          let(:pending_pay_in_advance) { false }

          it_behaves_like "a preview of the downgrade only"
        end
      end
    end

    context "with a scheduled downgrade (projection)" do
      let(:customer) { create(:customer, organization:, external_id: "downgrade_customer") }
      let(:current_plan) do
        create(:plan, organization:, interval: "monthly", pay_in_advance: true, amount_cents: 1000)
      end
      let(:next_plan) do
        create(:plan, organization:, interval: "monthly", pay_in_advance: true, amount_cents: 500)
      end
      let(:subscription) do
        create(
          :subscription,
          customer:,
          plan: current_plan,
          status: :active,
          billing_time: "anniversary",
          subscription_at: Time.zone.parse("2026-03-03"),
          started_at: Time.zone.parse("2026-03-03")
        )
      end
      let(:next_subscription) do
        create(
          :subscription,
          :pending,
          customer:,
          plan: next_plan,
          billing_time: "anniversary",
          previous_subscription: subscription,
          subscription_at: Time.zone.parse("2026-07-03")
        )
      end
      let(:preview_params) do
        {
          customer: {external_id: customer.external_id},
          subscriptions: {external_ids: [subscription.external_id]}
        }
      end

      before { next_subscription }

      it "serializes the pending plan's real first billing period" do
        travel_to(Time.zone.parse("2026-06-04T10:00:00Z")) do
          subject

          expect(response).to have_http_status(:success)

          subscriptions = json[:invoice][:subscriptions]
          expect(subscriptions.size).to eq(2)

          pending_plan = subscriptions.find { |s| s[:plan_code] == next_plan.code }
          expect(pending_plan).to be_present
          expect(pending_plan[:started_at]).to eq("2026-07-03T00:00:00.000Z")
          expect(pending_plan[:current_billing_period_started_at]).to eq("2026-07-03T00:00:00Z")
          expect(pending_plan[:current_billing_period_ending_at]).to eq("2026-08-02T23:59:59Z")
          expect(pending_plan[:current_billing_period_started_at])
            .not_to eq(pending_plan[:current_billing_period_ending_at])
        end
      end
    end

    context "with a not-yet-scheduled downgrade (plan_code)" do
      let(:customer) { create(:customer, organization:, external_id: "plan_change_customer") }
      let(:current_plan) do
        create(:plan, organization:, interval: "monthly", pay_in_advance: true, amount_cents: 1000)
      end
      let(:target_plan) do
        create(:plan, organization:, interval: "monthly", pay_in_advance: true, amount_cents: 500)
      end
      let(:subscription) do
        create(
          :subscription,
          customer:,
          plan: current_plan,
          status: :active,
          billing_time: "anniversary",
          subscription_at: Time.zone.parse("2026-03-03"),
          started_at: Time.zone.parse("2026-03-03")
        )
      end
      let(:preview_params) do
        {
          customer: {external_id: customer.external_id},
          subscriptions: {external_ids: [subscription.external_id], plan_code: target_plan.code}
        }
      end

      before { subscription }

      it "serializes the target plan's real first billing period" do
        travel_to(Time.zone.parse("2026-06-04T10:00:00Z")) do
          subject

          expect(response).to have_http_status(:success)

          pending_plan = json[:invoice][:subscriptions].find { |s| s[:plan_code] == target_plan.code }
          expect(pending_plan).to be_present
          expect(pending_plan[:started_at]).to eq("2026-07-03T00:00:00.000Z")
          expect(pending_plan[:current_billing_period_started_at]).to eq("2026-07-03T00:00:00Z")
          expect(pending_plan[:current_billing_period_ending_at]).to eq("2026-08-02T23:59:59Z")
          expect(pending_plan[:current_billing_period_started_at])
            .not_to eq(pending_plan[:current_billing_period_ending_at])
        end
      end
    end

    context "with a plan upgrade carrying a payment_term" do
      let(:customer) { create(:customer, organization:) }
      let(:current_plan) do
        create(:plan, organization:, interval: "monthly", pay_in_advance: true, amount_cents: 500)
      end
      let(:target_plan) do
        create(:plan, organization:, interval: "monthly", pay_in_advance: true, amount_cents: 1000)
      end
      let(:subscription) do
        create(
          :subscription,
          customer:,
          plan: current_plan,
          status: :active,
          billing_time: "anniversary",
          subscription_at: Time.zone.parse("2026-03-03"),
          started_at: Time.zone.parse("2026-03-03"),
          payment_term: {"term_type" => "net", "days" => 30}
        )
      end
      let(:preview_params) do
        {
          customer: {external_id: customer.external_id},
          subscriptions: {external_ids: [subscription.external_id], plan_code: target_plan.code},
          payment_term:
        }
      end

      before { subscription }

      context "when the term matches the current subscription's" do
        let(:payment_term) { {term_type: "net", days: 30} }

        it "previews the terminated and the new subscription on one invoice" do
          travel_to(Time.zone.parse("2026-06-04T10:00:00Z")) do
            subject

            expect(response).to have_http_status(:success)
            expect(json[:invoice][:payment_term]).to eq(term_type: "net", days: 30)
          end
        end
      end

      context "when the term differs from the current subscription's" do
        let(:payment_term) { {term_type: "end_of_month"} }

        it "rejects the preview, as the upgrade would bill them on separate invoices" do
          travel_to(Time.zone.parse("2026-06-04T10:00:00Z")) do
            subject

            expect(response).to have_http_status(:unprocessable_entity)
            expect(json[:error_details]).to eq(base: ["subscription_payment_terms_do_not_match"])
          end
        end
      end
    end

    context "with a plan upgrade carrying connections" do
      let(:customer) { create(:customer, organization:) }
      let(:current_plan) { create(:plan, organization:, pay_in_advance: true, amount_cents: 500) }
      let(:target_plan) { create(:plan, organization:, pay_in_advance: true, amount_cents: 1000) }
      let(:subscription) { create(:subscription, customer:, plan: current_plan, organization:) }
      let(:stripe) { create(:stripe_customer, customer:, code: "stripe_us", is_default: true) }
      let(:preview_params) do
        {
          customer: {external_id: customer.external_id},
          subscriptions: {external_ids: [subscription.external_id], plan_code: target_plan.code},
          connections: {payment: {code: "gocardless_eu"}}
        }
      end

      before do
        organization.enable_feature_flag!(:multi_connection)
        create(:gocardless_customer, customer:, code: "gocardless_eu")
        create(:billing_object_connection, owner: subscription, organization:, category: :payment, behavior: :specific, payment_provider_customer: stripe)
      end

      it "previews the new subscription with those connections and keeps the current one's" do
        expect { subject }.not_to change(BillingObjectConnection, :count)

        expect(response).to have_http_status(:success)
        new_subscription, current_subscription = json[:invoice][:subscriptions].partition { |s| s[:plan_code] == target_plan.code }.map(&:first)
        expect(new_subscription[:connections][:payment]).to eq(behavior: "specific", code: "gocardless_eu")
        expect(current_subscription[:connections][:payment]).to eq(behavior: "specific", code: "stripe_us")
      end

      context "when the multi_connection flag is disabled" do
        before { organization.disable_feature_flag!(:multi_connection) }

        it "returns a forbidden error" do
          subject

          expect(response).to have_http_status(:forbidden)
          expect(json[:code]).to eq("feature_unavailable")
        end
      end
    end

    context "when subscription has a minimum commitment and terminated_at is provided" do
      let(:timestamp) { Time.zone.parse("2026-01-15") }
      let(:commitment_customer) { create(:customer, organization:, external_id: "commitment_customer") }
      let(:commitment_plan) do
        create(:plan, organization:, interval: "yearly", pay_in_advance: false, amount_cents: 100_00)
      end
      let(:subscription) do
        create(
          :subscription,
          customer: commitment_customer,
          plan: commitment_plan,
          billing_time: "calendar",
          started_at: Time.zone.parse("2026-01-01"),
          subscription_at: Time.zone.parse("2026-01-01")
        )
      end
      let(:preview_params) do
        {
          customer: {external_id: commitment_customer.external_id},
          subscriptions: {
            external_ids: [subscription.external_id],
            terminated_at: "2026-07-01T00:00:00Z"
          }
        }
      end

      before do
        create(:commitment, :minimum_commitment, plan: commitment_plan, amount_cents: 1_000_00)
      end

      it "creates a preview invoice with a commitment true-up fee" do
        travel_to(timestamp) do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:invoice][:fees]).to include(
            hash_including(item: hash_including(type: "commitment"))
          )
        end
      end
    end
  end
end
