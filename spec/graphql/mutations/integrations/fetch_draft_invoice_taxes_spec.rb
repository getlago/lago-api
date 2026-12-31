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
