# frozen_string_literal: true

require "rails_helper"

RSpec.describe ScimTokens::RevokeService do
  subject(:result) { described_class.call(scim_token:) }

  include_context "with mocked security logger"

  let(:organization) { create(:organization, premium_integrations: ["scim"]) }
  let(:scim_token) { create(:scim_token, organization:, expires_at: 1.month.from_now.change(usec: 0)) }

  context "with a premium license", :premium do
    it "discards the token" do
      expect(result).to be_success
      expect(result.scim_token).to eq(scim_token)
      expect(scim_token.reload).to be_discarded
      expect(organization.scim_tokens.count).to eq(0)
    end

    it_behaves_like "produces a security log", "scim_token.deleted" do
      before { result }
    end

    it "logs the name and expiry only" do
      result

      expect(security_logger).to have_received(:produce).with(
        organization:,
        log_type: "scim_token",
        log_event: "scim_token.deleted",
        resources: {name: scim_token.name, expires_at: scim_token.expires_at.iso8601}
      )
    end

    context "when another request revoked the token after it was loaded" do
      before { ScimToken.find(scim_token.id).discard! }

      it "returns a not found failure" do
        expect(result).not_to be_success
        expect(result.error.error_code).to eq("scim_token_not_found")
      end

      it_behaves_like "does not produce a security log" do
        before { result }
      end
    end

    context "when the token is nil" do
      let(:scim_token) { nil }

      it "returns a not found failure" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.error_code).to eq("scim_token_not_found")
      end

      it_behaves_like "does not produce a security log" do
        before { result }
      end
    end
  end

  context "without the scim premium integration" do
    let(:organization) { create(:organization, premium_integrations: []) }

    it "still discards the token" do
      expect(result).to be_success
      expect(scim_token.reload).to be_discarded
    end
  end
end
