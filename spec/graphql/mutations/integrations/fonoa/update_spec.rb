# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Integrations::Fonoa::Update, :premium do
  include_context "with mocked security logger"

  let(:required_permission) { "organization:integrations:update" }
  let(:mutation) do
    <<-GQL
      mutation($input: UpdateFonoaIntegrationInput!) {
        updateFonoaIntegration(input: $input) {
          id
          code
          name
          apiKey
          environment
          lookupEnabled
        }
      }
    GQL
  end
  let(:integration) { create(:fonoa_integration, organization:, secrets: {api_key: "old-fonoa-key"}.to_json) }
  let(:input) { {id: integration.id, name: "Fonoa 2", apiKey: "new-fonoa-key"} }
  let(:calculations_url) { "https://api-demo.fonoa.com/tax/v2/calculations" }
  let(:check_status) { 200 }

  let_it_be(:organization) { create_default(:organization, premium_integrations: ["fonoa"]) }
  let_it_be(:membership) { create_default(:membership) }

  before do
    integration
    stub_request(:post, calculations_url)
      .to_return(status: check_status, body: {data: {id: "calc_1", result: {items: []}}}.to_json)
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "organization:integrations:update"

  context "with a new key Fonoa accepts" do
    subject(:result) { execute_query(query: mutation, input:) }

    it "checks the new key, then updates the integration" do
      expect(result["data"]["updateFonoaIntegration"]).to eq(
        "id" => integration.id,
        "code" => "fonoa",
        "name" => "Fonoa 2",
        "apiKey" => "••••••••…key",
        "environment" => "test",
        "lookupEnabled" => false
      )
      expect(
        a_request(:post, calculations_url).with(headers: {"Ocp-Apim-Subscription-Key" => "new-fonoa-key"})
      ).to have_been_made.once
      expect(integration.reload.api_key).to eq("new-fonoa-key")
    end

    it_behaves_like "produces a security log", "integration.updated" do
      before { result }
    end
  end

  context "when Fonoa refuses the new key" do
    let(:check_status) { 403 }

    it "answers invalid_api_key on apiKey and keeps the stored integration" do
      result = execute_query(query: mutation, input:)

      expect_graphql_error(result:, message: "unprocessable_entity", details: {apiKey: ["invalid_api_key"]})
      integration.reload
      expect(integration.name).to eq("Fonoa Integration")
      expect(integration.api_key).to eq("old-fonoa-key")
    end
  end

  context "when Fonoa throttles the check of the new key" do
    let(:check_status) { 429 }

    it "answers too_many_provider_requests and keeps the stored key" do
      result = execute_query(query: mutation, input:)

      expect_graphql_error(result:, message: "too_many_provider_requests")
      expect(integration.reload.api_key).to eq("old-fonoa-key")
    end
  end

  context "with the obfuscated key sent back" do
    let(:input) do
      {id: integration.id, apiKey: "••••••••…key", lookupEnabled: true}
    end

    it "keeps the stored key and makes no connection check" do
      result = execute_query(query: mutation, input:)

      expect(result["data"]["updateFonoaIntegration"]).to include("environment" => "test", "lookupEnabled" => true)
      expect(a_request(:post, %r{fonoa\.com/tax/v2/calculations})).not_to have_been_made
      expect(integration.reload.api_key).to eq("old-fonoa-key")
    end
  end

  context "with an integration of another organization" do
    let(:integration) { create(:fonoa_integration, organization: create(:organization, premium_integrations: ["fonoa"])) }

    it "answers not found" do
      result = execute_query(query: mutation, input:)

      expect_graphql_error(result:, message: "not_found")
      expect(a_request(:post, calculations_url)).not_to have_been_made
    end
  end

  context "without the Fonoa premium integration" do
    let(:organization) { create(:organization, premium_integrations: []) }

    it "answers premium_integration_missing without calling Fonoa" do
      result = execute_query(query: mutation, input:)

      expect_graphql_error(result:, message: "premium_integration_missing")
      expect(a_request(:post, calculations_url)).not_to have_been_made
      expect(integration.reload.api_key).to eq("old-fonoa-key")
    end
  end
end
