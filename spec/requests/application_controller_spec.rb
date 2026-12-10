# frozen_string_literal: true

require "rails_helper"

RSpec.describe ApplicationController do
  describe "GET /health" do
    it "returns the application health check" do
      get "/health"

      expect(response.status).to be(200)
      expect(json[:message]).to eq("Success")
      expect(json[:version]).to be_present
      expect(json[:github_url]).to be_present
    end
  end

  describe "Missing resources" do
    it "returns a 404 response" do
      get "/not_found"
      expect(response).to be_not_found_error("resource")
    end

    it "answers the SCIM 401 under /scim/v2 and keeps the Lago 404 elsewhere" do
      get "/scim/v2/anything"

      expect(response.status).to eq(401)
      expect(response.media_type).to eq("application/scim+json")
      expect(json).to eq(schemas: ["urn:ietf:params:scim:api:messages:2.0:Error"], status: "401", detail: "Unauthorized")

      get "/api/unknown"
      expect(response).to be_not_found_error("resource")
    end
  end
end
