# frozen_string_literal: true

require "rails_helper"

RSpec.describe Scim::DiscoveryController, :premium do
  let(:organization) { create(:organization, premium_integrations: ["scim"]) }
  let(:scim_token) { create(:scim_token, organization:) }
  let(:headers) { {"Authorization" => "Bearer #{scim_token.token}"} }
  let(:schema_urn) { "urn:ietf:params:scim:schemas:core:2.0:Example" }
  let(:empty_list) do
    {
      schemas: ["urn:ietf:params:scim:api:messages:2.0:ListResponse"],
      totalResults: 0,
      startIndex: 1,
      itemsPerPage: 0,
      Resources: []
    }
  end

  before { Auth::AttemptsThrottle.store = ActiveSupport::Cache::MemoryStore.new }

  def expect_scim_response(body)
    expect(response.status).to eq(200)
    expect(response.media_type).to eq("application/scim+json")
    expect(json).to eq(body)
  end

  def expect_scim_error(status, detail)
    expect(response.status).to eq(status)
    expect(response.media_type).to eq("application/scim+json")
    expect(json).to eq(
      schemas: ["urn:ietf:params:scim:api:messages:2.0:Error"],
      status: status.to_s,
      detail:
    )
  end

  shared_examples "a discovery endpoint" do |path|
    it "answers 403 to a filter" do
      get("#{path}?filter=id%20eq%20%22User%22", headers:)

      expect_scim_error(403, "Filtering is not supported on this endpoint")
    end

    it "answers 403 to an empty filter" do
      get("#{path}?filter", headers:)

      expect_scim_error(403, "Filtering is not supported on this endpoint")
    end

    it "answers 401 without a valid token, even with a filter" do
      get(path)
      expect_scim_error(401, "Unauthorized")

      get("#{path}?filter=foo", headers: {"Authorization" => "Bearer foo"})
      expect_scim_error(401, "Unauthorized")
    end

    context "when the organization has no scim premium integration" do
      let(:organization) { create(:organization, premium_integrations: []) }

      it "answers 403" do
        get(path, headers:)

        expect_scim_error(403, "Forbidden")
      end
    end
  end

  describe "GET /scim/v2/ServiceProviderConfig" do
    it_behaves_like "a discovery endpoint", "/scim/v2/ServiceProviderConfig"

    it "describes what the SCIM API supports" do
      get("/scim/v2/ServiceProviderConfig", headers:)

      expect_scim_response(
        schemas: ["urn:ietf:params:scim:schemas:core:2.0:ServiceProviderConfig"],
        patch: {supported: true},
        bulk: {supported: false, maxOperations: 0, maxPayloadSize: 0},
        filter: {supported: true, maxResults: 100},
        changePassword: {supported: false},
        sort: {supported: false},
        etag: {supported: false},
        authenticationSchemes: [
          {
            type: "oauthbearertoken",
            name: "OAuth Bearer Token",
            description: "Authentication with a Lago SCIM token sent in the Authorization header"
          }
        ],
        meta: {
          resourceType: "ServiceProviderConfig",
          location: "#{ENV["LAGO_API_URL"]}/scim/v2/ServiceProviderConfig"
        }
      )
    end
  end

  describe "GET /scim/v2/ResourceTypes" do
    it_behaves_like "a discovery endpoint", "/scim/v2/ResourceTypes"

    it "answers an empty list, whatever the paging and sorting parameters" do
      get("/scim/v2/ResourceTypes", headers:)
      expect_scim_response(empty_list)

      get("/scim/v2/ResourceTypes?startIndex=5&count=1&sortBy=id", headers:)
      expect_scim_response(empty_list)
    end
  end

  describe "GET /scim/v2/ResourceTypes/:id" do
    it_behaves_like "a discovery endpoint", "/scim/v2/ResourceTypes/User"

    it "answers 404 to a resource type without endpoint" do
      get("/scim/v2/ResourceTypes/User", headers:)

      expect_scim_error(404, "Resource not found")
    end

    it "accepts an id with a dot" do
      get("/scim/v2/ResourceTypes/foo.bar", headers:)

      expect_scim_error(404, "Resource not found")
      expect(request.path_parameters).to eq(controller: "scim/discovery", action: "resource_type", id: "foo.bar")
    end
  end

  describe "GET /scim/v2/Schemas" do
    it_behaves_like "a discovery endpoint", "/scim/v2/Schemas"

    it "answers an empty list, whatever the paging and sorting parameters" do
      get("/scim/v2/Schemas", headers:)
      expect_scim_response(empty_list)

      get("/scim/v2/Schemas?startIndex=5&count=1&sortBy=id", headers:)
      expect_scim_response(empty_list)
    end
  end

  describe "GET /scim/v2/Schemas/:id" do
    it_behaves_like "a discovery endpoint", "/scim/v2/Schemas/urn:ietf:params:scim:schemas:core:2.0:User"

    it "answers 404 to an unknown schema" do
      get("/scim/v2/Schemas/urn:ietf:params:scim:schemas:core:2.0:User", headers:)

      expect_scim_error(404, "Resource not found")
    end
  end

  context "with registered resource types" do
    let(:example_type) do
      {
        schemas: ["urn:ietf:params:scim:schemas:core:2.0:ResourceType"],
        id: "Example",
        name: "Example",
        endpoint: "/Examples",
        schema: schema_urn,
        meta: {
          resourceType: "ResourceType",
          location: "#{ENV["LAGO_API_URL"]}/scim/v2/ResourceTypes/Example"
        }
      }
    end
    let(:other_type) do
      {
        schemas: ["urn:ietf:params:scim:schemas:core:2.0:ResourceType"],
        id: "Other",
        name: "Other",
        endpoint: "/Others",
        schema: "urn:ietf:params:scim:schemas:core:2.0:Other",
        meta: {
          resourceType: "ResourceType",
          location: "#{ENV["LAGO_API_URL"]}/scim/v2/ResourceTypes/Other"
        }
      }
    end

    before do
      stub_const(
        "Scim::DiscoveryController::RESOURCE_TYPES",
        [
          {id: "Example", name: "Example", endpoint: "/Examples", schema: schema_urn},
          {id: "Other", name: "Other", endpoint: "/Others", schema: "urn:ietf:params:scim:schemas:core:2.0:Other"}
        ]
      )
    end

    it "lists them in order, whatever the paging and sorting parameters" do
      list = empty_list.merge(totalResults: 2, itemsPerPage: 2, Resources: [example_type, other_type])

      get("/scim/v2/ResourceTypes", headers:)
      expect_scim_response(list)

      get("/scim/v2/ResourceTypes?startIndex=5&count=0&sortBy=id", headers:)
      expect_scim_response(list)
    end

    it "returns the bare object by id" do
      get("/scim/v2/ResourceTypes/Other", headers:)

      expect_scim_response(other_type)
    end

    it "strips a null byte from the id in the path" do
      get("/scim/v2/ResourceTypes/Other%00", headers:)

      expect_scim_response(other_type)
    end

    it "answers 404 to its id in another case" do
      get("/scim/v2/ResourceTypes/example", headers:)

      expect_scim_error(404, "Resource not found")
    end

    it "does not list them as schemas" do
      get("/scim/v2/Schemas", headers:)

      expect_scim_response(empty_list)
    end
  end

  context "with a registered schema" do
    let(:schema) do
      {
        schemas: ["urn:ietf:params:scim:schemas:core:2.0:Schema"],
        id: schema_urn,
        name: "Example",
        attributes: [{name: "displayName", type: "string"}],
        meta: {
          resourceType: "Schema",
          location: "#{ENV["LAGO_API_URL"]}/scim/v2/Schemas/#{schema_urn}"
        }
      }
    end

    before do
      stub_const(
        "Scim::DiscoveryController::SCHEMAS",
        [{id: schema_urn, name: "Example", attributes: [{name: "displayName", type: "string"}]}]
      )
    end

    it "lists it, whatever the paging and sorting parameters" do
      list = empty_list.merge(totalResults: 1, itemsPerPage: 1, Resources: [schema])

      get("/scim/v2/Schemas", headers:)
      expect_scim_response(list)

      get("/scim/v2/Schemas?startIndex=5&count=0&sortBy=id", headers:)
      expect_scim_response(list)
    end

    it "returns the bare object by URN, raw or percent-encoded" do
      get("/scim/v2/Schemas/#{schema_urn}", headers:)
      expect_scim_response(schema)

      get("/scim/v2/Schemas/#{CGI.escape(schema_urn)}", headers:)
      expect_scim_response(schema)
    end

    it "answers 404 to its URN in another case" do
      get("/scim/v2/Schemas/#{schema_urn.downcase}", headers:)

      expect_scim_error(404, "Resource not found")
    end
  end

  describe "other requests under /scim/v2" do
    it "answers the catch-all 404 to another verb" do
      post("/scim/v2/Schemas", headers:)

      expect_scim_error(404, "Resource not found")
      expect(request.path_parameters).to include(controller: "scim/base", action: "not_found")
    end

    %w[ServiceProviderConfig ResourceTypes Schemas].each do |name|
      it "answers the catch-all 404 to #{name} with a format extension" do
        get("/scim/v2/#{name}.json", headers:)

        expect_scim_error(404, "Resource not found")
        expect(request.path_parameters).to include(controller: "scim/base", action: "not_found")
      end
    end

    it "answers the catch-all 404 to another path" do
      get("/scim/v2/Users", headers:)

      expect_scim_error(404, "Resource not found")
      expect(request.path_parameters).to include(controller: "scim/base", action: "not_found")
    end
  end
end
