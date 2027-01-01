# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Integrations::FetchDraftInvoiceTaxes do
  let(:required_permission) { "invoices:create" }
  let(:integration) { create(:anrok_integration, organization:) }
  let(:integration_customer) { create(:anrok_customer, integration:, customer:) }
  let(:currency) { "EUR" }
  let(:current_time) { DateTime.new(2023, 7, 19, 12, 12) }
  let(:fees) do
    [
      {
        addOnId: add_on_first.id,
        unitAmountCents: 1200,
        units: 2,
        description: "desc-123",
        invoiceDisplayName: "fee-123",
        fromDatetime: current_time.utc.iso8601(3),
        toDatetime: current_time.utc.iso8601(3)
      },
      {
        addOnId: add_on_second.id,
        unitAmountCents: 400,
        units: 1,
        description: "desc-12345",
        invoiceDisplayName: "fee-12345",
        fromDatetime: current_time.utc.iso8601(3),
        toDatetime: current_time.utc.iso8601(3)
      }
    ]
  end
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
      mappable_id: add_on_first.id,
      settings: {external_id: "m1", external_account_code: "m11", external_name: ""}
    )
  end
  let(:body) do
    path = Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/success_response.json")
    File.read(path)
  end
  let(:mutation) do
    <<-GQL
      mutation($input: FetchDraftInvoiceTaxesInput!) {
        fetchDraftInvoiceTaxes(input: $input) {
          collection {
            itemId
            itemCode
            amountCents
            taxAmountCents
            taxBreakdown {
              name
              rate
              taxAmount
              type
              enumedTaxCode
            }
          }
        }
      }
    GQL
  end

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:user) { create_default(:user) }
  let_it_be(:membership) { create_default(:membership) }
  let_it_be(:customer) { create_default(:customer, organization:) }
  let_it_be(:add_on_first) { create_default(:add_on, organization:) }
  let_it_be(:add_on_second) { create_default(:add_on, amount_cents: 400, organization:) }

  before do
    integration_customer
    integration_collection_mapping1
    integration_mapping_add_on

    stub_nango_action(status: 200, body:)
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "invoices:create"

  it "fetches tax results" do
    result = execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {
        input: {
          customerId: customer.id,
          currency:,
          fees:
        }
      }
    )

    result_data = result["data"]["fetchDraftInvoiceTaxes"]["collection"]

    fee = result_data.first

    expect(fee["itemId"]).to eq("lago_fee_id")
    expect(fee["itemCode"]).to eq("lago_default_b2b")
    expect(fee["amountCents"]).to eq("9900")
    expect(fee["taxAmountCents"]).to eq("990")

    breakdown1 = fee["taxBreakdown"].first

    expect(breakdown1["name"]).to eq("GST/HST")
    expect(breakdown1["rate"]).to eq(0.1)
    expect(breakdown1["taxAmount"]).to eq("990")
    expect(breakdown1["type"]).to eq("tax_exempt")
    expect(breakdown1["enumedTaxCode"]).to eq(nil)

    breakdown2 = fee["taxBreakdown"].last

    expect(breakdown2["name"]).to eq("Reverse charge")
    expect(breakdown2["rate"]).to eq(0.0)
    expect(breakdown2["taxAmount"]).to eq("0")
    expect(breakdown2["type"]).to eq("exempt")
    expect(breakdown2["enumedTaxCode"]).to eq("reverse_charge")

    expect(nango_action_payloads.sole.dig("input", 0, "fees").map { |item| item["item_id"] }).to eq([add_on_first.id, add_on_second.id])
  end

  context "when a fee has no amount" do
    let(:fees) do
      [
        {
          addOnId: add_on_first.id,
          unitAmountCents: 1200,
          units: 2,
          description: "desc-123",
          invoiceDisplayName: "fee-123",
          fromDatetime: current_time.utc.iso8601(3),
          toDatetime: current_time.utc.iso8601(3)
        },
        {
          addOnId: add_on_second.id,
          unitAmountCents: 0,
          units: 1,
          description: "desc-12345",
          invoiceDisplayName: "fee-12345",
          fromDatetime: current_time.utc.iso8601(3),
          toDatetime: current_time.utc.iso8601(3)
        }
      ]
    end

    it "excludes it from the request" do
      execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            customerId: customer.id,
            currency:,
            fees:
          }
        }
      )

      expect(nango_action_payloads.sole.dig("input", 0, "fees").map { |fee| fee["item_id"] }).to eq([add_on_first.id])
    end
  end

  context "when the same add-on is added twice" do
    subject(:result) do
      execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {input: {customerId: customer.id, currency:, fees:}}
      )
    end

    let(:fees) do
      Array.new(2) do
        {
          addOnId: add_on_first.id,
          unitAmountCents: 1000,
          units: 1,
          fromDatetime: current_time.utc.iso8601(3),
          toDatetime: current_time.utc.iso8601(3)
        }
      end
    end

    it "sends one line per fee" do
      expect(result["errors"]).to be_nil
      expect(nango_action_payloads.sole.dig("input", 0, "fees").map { |fee| fee.slice("item_id", "amount_cents") }).to eq(
        [
          {"item_id" => add_on_first.id, "amount_cents" => 1000},
          {"item_id" => add_on_first.id, "amount_cents" => 1000}
        ]
      )
    end

    context "when the customer uses Avalara" do
      let(:integration) { create(:avalara_integration, organization:) }
      let(:integration_customer) { create(:avalara_customer, integration:, customer:) }

      it "sends one line per fee" do
        expect(result["errors"]).to be_nil
        expect(nango_action_payloads.sole.dig("input", 0, "fees").map { |fee| fee.slice("item_id", "amount") }).to eq(
          [
            {"item_id" => add_on_first.id, "amount" => "10.0"},
            {"item_id" => add_on_first.id, "amount" => "10.0"}
          ]
        )
      end
    end
  end

  context "when no fee has an amount" do
    let(:fees) do
      [
        {
          addOnId: add_on_first.id,
          unitAmountCents: 0,
          units: 2,
          description: "desc-123",
          invoiceDisplayName: "fee-123",
          fromDatetime: current_time.utc.iso8601(3),
          toDatetime: current_time.utc.iso8601(3)
        }
      ]
    end

    it "still asks the provider, standing the request on a single fee" do
      execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            customerId: customer.id,
            currency:,
            fees:
          }
        }
      )

      expect(nango_action_payloads.sole.dig("input", 0, "fees").map { |fee| fee["item_id"] }).to eq([add_on_first.id])
    end
  end

  context "when there is tax error" do
    let(:body) do
      path = Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/failure_response.json")
      File.read(path)
    end

    it "returns validation error" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {
          input: {
            customerId: customer.id,
            currency:,
            fees:
          }
        }
      )

      response = result["errors"].first["extensions"]

      expect(response["status"]).to eq(422)
      expect(response["details"]["taxError"]).to include("taxDateTooFarInFuture")
    end
  end

  context "when the customer uses Fonoa" do
    subject(:result) do
      execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {input: {customerId: fonoa_customer.id, currency:, fees:}}
      )
    end

    let(:fonoa_customer) { create(:customer, organization:, country: "FR") }
    let(:integration) { create(:fonoa_integration, organization:) }
    let(:integration_customer) { create(:fonoa_customer, integration:, customer: fonoa_customer) }
    let(:integration_collection_mapping1) do
      create(:fonoa_collection_mapping, integration:, mapping_type: :fallback_item, settings: {external_id: "fs_0504020000", external_name: "SaaS"})
    end
    let(:integration_mapping_add_on) do
      create(:fonoa_mapping, integration:, mappable_type: "AddOn", mappable_id: add_on_first.id, settings: {external_id: "fs_0504010000", external_name: "Software"})
    end
    let(:calculations_url) { "https://api-demo.fonoa.com/tax/v2/calculations" }
    # 2 x 12 EUR and 4 EUR, taxed at 20 %.
    let(:calculation) do
      {
        data: {
          result: {
            total_net: "28.0",
            total_taxes: [{type: "indirect", tax_type: "VAT", amount: "5.6"}],
            items: [
              {id: "1", indirect_tax_amount: "4.8", tax_breakdown: [{name: "VAT", rate: "0.2", amount: "4.8", type: "vat"}]},
              {id: "2", indirect_tax_amount: "0.8", tax_breakdown: [{name: "VAT", rate: "0.2", amount: "0.8", type: "vat"}]}
            ]
          }
        }
      }
    end

    before do
      stub_request(:post, calculations_url)
        .to_return(status: 200, body: calculation.to_json, headers: {"Content-Type" => "application/json"})
    end

    it "fetches the Fonoa taxes of the form" do
      collection = result["data"]["fetchDraftInvoiceTaxes"]["collection"]

      expect(collection.map { |fee| [fee["itemId"], fee["amountCents"], fee["taxAmountCents"]] })
        .to eq([[add_on_first.id, "2400", "480"], [add_on_second.id, "400", "80"]])
      expect(collection.first["taxBreakdown"].sole).to include("name" => "VAT", "rate" => 0.2, "taxAmount" => "480")
      expect(WebMock).to have_requested(:post, calculations_url).with { |request|
        transaction = JSON.parse(request.body)["transaction"]
        !transaction.key?("id") &&
          transaction["description"] == "lago_draft" &&
          transaction["items"].map { |item| item["tax_category_code"] } == ["fs_0504010000", "fs_0504020000"] &&
          transaction["items"].map { |item| item["description"] } == ["fee-123", "fee-12345"]
      }.once
    end

    context "when the form names another billing entity" do
      subject(:result) do
        execute_graphql(
          current_user: membership.user,
          current_organization: organization,
          permissions: required_permission,
          query: mutation,
          variables: {input: {customerId: fonoa_customer.id, billingEntityId: billing_entity_id, currency:, fees:}}
        )
      end

      let(:billing_entity) { create(:billing_entity, organization:, code: "entity_de", country: "DE") }
      let(:billing_entity_id) { billing_entity.id }

      it "sends that billing entity as the supplier" do
        result

        expect(WebMock).to have_requested(:post, calculations_url).with { |request|
          JSON.parse(request.body)["supplier"].values_at("id", "country") == ["entity_de", "de"]
        }.once
      end

      context "when the billing entity id is blank" do
        let(:billing_entity_id) { "" }
        let(:customer_billing_entity) { create(:billing_entity, organization:, code: "entity_it", country: "IT") }
        let(:fonoa_customer) { create(:customer, organization:, country: "FR", billing_entity: customer_billing_entity) }

        it "sends the billing entity of the customer as the supplier" do
          result

          expect(WebMock).to have_requested(:post, calculations_url).with { |request|
            JSON.parse(request.body)["supplier"].values_at("id", "country") == ["entity_it", "it"]
          }.once
        end
      end

      context "when the billing entity does not exist" do
        let(:billing_entity_id) { SecureRandom.uuid }

        it "returns a not found error without calling Fonoa" do
          expect_not_found(result, details: {billingEntity: ["not_found"]})
          expect(WebMock).not_to have_requested(:post, calculations_url)
        end
      end

      context "when the billing entity belongs to another organization" do
        let(:billing_entity) { create(:billing_entity, organization: create(:organization)) }

        it "returns a not found error without calling Fonoa" do
          expect_not_found(result, details: {billingEntity: ["not_found"]})
          expect(WebMock).not_to have_requested(:post, calculations_url)
        end
      end

      context "when the billing entity is archived" do
        let(:billing_entity) { create(:billing_entity, :archived, organization:) }

        it "returns a not found error without calling Fonoa" do
          expect_not_found(result, details: {billingEntity: ["not_found"]})
          expect(WebMock).not_to have_requested(:post, calculations_url)
        end
      end
    end

    context "when the form has no currency" do
      subject(:result) do
        execute_graphql(
          current_user: membership.user,
          current_organization: organization,
          permissions: required_permission,
          query: mutation,
          variables: {input: {customerId: fonoa_customer.id, fees:}}
        )
      end

      let(:fonoa_customer) { create(:customer, organization:, country: "FR", currency: "USD") }

      it "fetches the taxes in the currency of the customer" do
        collection = result["data"]["fetchDraftInvoiceTaxes"]["collection"]

        expect(collection.map { |fee| fee["taxAmountCents"] }).to eq(["480", "80"])
        expect(WebMock).to have_requested(:post, calculations_url).with { |request|
          JSON.parse(request.body)["transaction"]["currency"] == "USD"
        }.once
      end

      context "when the customer has no currency either" do
        let(:fonoa_customer) { create(:customer, organization:, country: "FR", currency: nil) }

        it "returns a validation error without calling Fonoa" do
          expect_unprocessable_entity(result, details: {currency: ["value_is_mandatory"]})
          expect(WebMock).not_to have_requested(:post, calculations_url)
        end
      end
    end

    context "when the form names a currency other than the customer's" do
      let(:fonoa_customer) { create(:customer, organization:, country: "FR", currency: "USD") }

      it "fetches the taxes in the currency of the form" do
        collection = result["data"]["fetchDraftInvoiceTaxes"]["collection"]

        expect(collection.map { |fee| fee["taxAmountCents"] }).to eq(["480", "80"])
        expect(WebMock).to have_requested(:post, calculations_url).with { |request|
          JSON.parse(request.body)["transaction"]["currency"] == "EUR"
        }.once
      end
    end

    context "when only the form has a currency" do
      let(:fonoa_customer) { create(:customer, organization:, country: "FR", currency: nil) }

      it "fetches the taxes in the currency of the form" do
        collection = result["data"]["fetchDraftInvoiceTaxes"]["collection"]

        expect(collection.map { |fee| fee["taxAmountCents"] }).to eq(["480", "80"])
        expect(WebMock).to have_requested(:post, calculations_url).with { |request|
          JSON.parse(request.body)["transaction"]["currency"] == "EUR"
        }.once
      end
    end

    context "when a fee has no display name" do
      before { fees.first.delete(:invoiceDisplayName) }

      it "describes the line with the add-on name" do
        result

        expect(WebMock).to have_requested(:post, calculations_url).with { |request|
          JSON.parse(request.body).dig("transaction", "items", 0, "description") == add_on_first.invoice_name
        }.once
      end
    end

    context "when Fonoa is down" do
      before { stub_request(:post, calculations_url).to_return(status: 503, body: "") }

      it "returns a third party error naming Fonoa" do
        response = result["errors"].first["extensions"]

        expect(response["status"]).to eq(422)
        expect(response["code"]).to eq("third_party_error")
        expect(response["details"]).to eq("error" => "fonoa:  - The tax provider is temporarily unavailable. Try again later.")
      end
    end

    context "when Fonoa refuses the taxes" do
      before do
        stub_request(:post, calculations_url)
          .to_return(status: 400, body: {errors: [{field: "customer.country", message: "Invalid value"}]}.to_json)
      end

      it "returns a tax error" do
        response = result["errors"].first["extensions"]

        expect(response["code"]).to eq("unprocessable_entity")
        expect(response["details"]).to eq("taxError" => ["validation"])
      end
    end
  end

  context "when the billing entity of the form does not exist" do
    it "returns a not found error without calling the provider" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {input: {customerId: customer.id, billingEntityId: SecureRandom.uuid, currency:, fees:}}
      )

      expect_not_found(result, details: {billingEntity: ["not_found"]})
      expect(a_request(:post, nango_action_endpoint)).not_to have_been_made
    end
  end

  context "when neither the form nor the customer has a currency" do
    let(:customer) { create(:customer, organization:, currency: nil) }

    it "returns a validation error without calling the provider" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {input: {customerId: customer.id, fees:}}
      )

      expect_unprocessable_entity(result, details: {currency: ["value_is_mandatory"]})
      expect(a_request(:post, nango_action_endpoint)).not_to have_been_made
    end
  end

  context "when the tax provider fails with a retryable error" do
    subject(:result) do
      execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mutation,
        variables: {input: {customerId: customer.id, currency:, fees:}}
      )
    end

    context "when the provider answers 502" do
      before { stub_nango_action_failing_with(Integrations::Aggregator::BadGatewayError) }

      it "returns a third party error naming the provider" do
        response = result["errors"].first["extensions"]

        expect(response["status"]).to eq(422)
        expect(response["code"]).to eq("third_party_error")
        expect(response["details"]).to eq(
          "error" => "anrok:  - The tax provider is temporarily unavailable. Try again later."
        )
      end
    end

    context "when the provider answers 503" do
      before { stub_nango_action_failing_with(Integrations::Aggregator::ServerError) }

      it "returns a third party error naming the provider" do
        response = result["errors"].first["extensions"]

        expect(response["status"]).to eq(422)
        expect(response["code"]).to eq("third_party_error")
        expect(response["details"]).to eq("error" => "anrok:  - The tax provider is temporarily unavailable. Try again later.")
      end
    end

    context "when the provider request times out" do
      before { stub_nango_action_failing_with(Integrations::Aggregator::TimeoutError) }

      it "returns a third party error naming the provider" do
        response = result["errors"].first["extensions"]

        expect(response["status"]).to eq(422)
        expect(response["code"]).to eq("third_party_error")
        expect(response["details"]).to eq("error" => "anrok:  - The tax provider is temporarily unavailable. Try again later.")
      end
    end

    context "when the provider request limit is reached" do
      before { stub_nango_action_failing_with(Integrations::Aggregator::RequestLimitError) }

      it "returns a third party error naming the provider" do
        response = result["errors"].first["extensions"]

        expect(response["status"]).to eq(422)
        expect(response["code"]).to eq("third_party_error")
        expect(response["details"]).to eq(
          "error" => "anrok:  - The tax provider is temporarily unavailable. Try again later."
        )
      end
    end

    context "when the provider is throttled" do
      before do
        allow(Throttling).to receive(:for).with(:anrok).and_return(instance_double(Throttling::Base, check: false))
      end

      it "returns a third party error naming the provider" do
        response = result["errors"].first["extensions"]

        expect(response["status"]).to eq(422)
        expect(response["code"]).to eq("third_party_error")
        expect(response["details"]).to eq(
          "error" => "anrok:  - The tax provider is temporarily unavailable. Try again later."
        )
        expect(a_request(:post, nango_action_endpoint)).not_to have_been_made
      end
    end

    context "when the customer uses Avalara" do
      let(:integration) { create(:avalara_integration, organization:) }
      let(:integration_customer) { create(:avalara_customer, integration:, customer:) }

      before { stub_nango_action_failing_with(Integrations::Aggregator::BadGatewayError) }

      it "returns a third party error naming the provider" do
        response = result["errors"].first["extensions"]

        expect(response["status"]).to eq(422)
        expect(response["code"]).to eq("third_party_error")
        expect(response["details"]).to eq(
          "error" => "avalara:  - The tax provider is temporarily unavailable. Try again later."
        )
      end
    end
  end
end
