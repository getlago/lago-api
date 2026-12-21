# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Integrations::Fonoa::Create, :premium do
  include_context "with mocked security logger"

  let(:required_permission) { "organization:integrations:create" }
  let(:mutation) do
    <<-GQL
      mutation($input: CreateFonoaIntegrationInput!) {
        createFonoaIntegration(input: $input) {
          id
          code
          name
          apiKey
          environment
          lookupEnabled
          hasMappingsConfigured
          failedInvoicesCount
        }
      }
    GQL
  end
  let(:input) do
    {code: "fonoa_prod", name: "Fonoa", apiKey: "sk_fonoa_key", environment: "production", lookupEnabled: true}
  end
  let(:tax_codes_url) { "https://codes.example.com/fonoa.csv" }
  let(:calculations_url) { "https://api.fonoa.com/tax/v2/calculations" }
  let(:check_status) { 200 }

  let_it_be(:organization) { create_default(:organization, premium_integrations: ["fonoa"]) }
  let_it_be(:membership) { create_default(:membership) }

  before do
    stub_const("ENV", ENV.to_h.merge("LAGO_FONOA_TAX_CODES_URL" => tax_codes_url))
    stub_request(:get, tax_codes_url).to_return(status: 200, body: "code,label\nfs_0504020000,SaaS\n")
    stub_request(:post, calculations_url)
      .to_return(status: check_status, body: {data: {id: "calc_1", result: {items: []}}}.to_json)
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "organization:integrations:create"

  context "with a key Fonoa accepts" do
    subject(:result) { execute_query(query: mutation, input:) }

    it "checks the key, then creates the integration" do
      result_data = result["data"]["createFonoaIntegration"]

      expect(result_data).to eq(
        "id" => Integrations::FonoaIntegration.sole.id,
        "code" => "fonoa_prod",
        "name" => "Fonoa",
        "apiKey" => "••••••••…key",
        "environment" => "production",
        "lookupEnabled" => true,
        "hasMappingsConfigured" => false,
        "failedInvoicesCount" => 0
      )
      expect(
        a_request(:post, calculations_url).with(headers: {"Ocp-Apim-Subscription-Key" => "sk_fonoa_key"})
      ).to have_been_made.once
      expect(Integrations::FonoaIntegration.sole.api_key).to eq("sk_fonoa_key")
    end

    it_behaves_like "produces a security log", "integration.created" do
      before { result }
    end
  end

  context "when Fonoa refuses the key" do
    let(:check_status) { 401 }

    it "answers invalid_api_key on apiKey and saves nothing" do
      result = execute_query(query: mutation, input:)

      expect_graphql_error(result:, message: "unprocessable_entity", details: {apiKey: ["invalid_api_key"]})
      expect(Integrations::FonoaIntegration.count).to eq(0)
      expect(IntegrationItem.count).to eq(0)
    end
  end

  context "when Fonoa throttles the check" do
    let(:check_status) { 429 }

    it "answers too_many_provider_requests and saves nothing" do
      result = execute_query(query: mutation, input:)

      expect_graphql_error(result:, message: "too_many_provider_requests")
      expect(Integrations::FonoaIntegration.count).to eq(0)
    end
  end

  context "without the Fonoa premium integration" do
    let(:organization) { create(:organization, premium_integrations: []) }

    it "answers premium_integration_missing without calling Fonoa" do
      result = execute_query(query: mutation, input:)

      expect_graphql_error(result:, message: "premium_integration_missing")
      expect(a_request(:post, calculations_url)).not_to have_been_made
      expect(Integrations::FonoaIntegration.count).to eq(0)
    end
  end
end
