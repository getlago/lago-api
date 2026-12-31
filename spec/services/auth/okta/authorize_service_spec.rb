# frozen_string_literal: true

require "rails_helper"

RSpec.describe Auth::Okta::AuthorizeService do
  subject(:service) { described_class.new(email:) }

  let(:organization) { create(:organization) }
  let(:okta_integration) { create(:okta_integration) }
  let(:email) { "foo@#{okta_integration.domain}" }

  before { okta_integration }

  describe "#authorize" do
    it "returns an authorize url" do
      result = service.call

      expect(result).to be_success
      expect(result.url).to include(okta_integration.organization_name.downcase)
      expect(result.url).to include(okta_integration.client_id)
    end

    context "when caching the state" do
      before { allow(Rails.cache).to receive(:write).and_call_original }

      it "caches the email, the integration id and the code verifier in a Hash under the state for 90 seconds" do
        result = service.call
        state = Rack::Utils.parse_query(URI.parse(result.url).query)["state"]

        expect(Rails.cache).to have_received(:write).with(
          state,
          {"email" => email, "integration_id" => okta_integration.id, "code_verifier" => an_instance_of(String)},
          expires_in: 90.seconds
        )
      end
    end

    context "when reading the cached code verifier", cache: :memory do
      def authorize
        url = described_class.call(email:).url
        url_params = Rack::Utils.parse_query(URI.parse(url).query)

        [url, url_params, Rails.cache.read(url_params["state"])["code_verifier"]]
      end

      it "sends the S256 challenge of the verifier" do
        _url, url_params, code_verifier = authorize
        expected_challenge = Base64.urlsafe_encode64(Digest::SHA256.digest(code_verifier), padding: false)

        expect(url_params["code_challenge_method"]).to eq("S256")
        expect(url_params["code_challenge"]).to eq(expected_challenge)
      end

      it "creates a new RFC 7636 verifier for each authorize and keeps it out of the url" do
        first_url, _params, first_verifier = authorize
        second_url, _params, second_verifier = authorize

        expect([first_verifier, second_verifier]).to all(match(/\A[A-Za-z0-9\-._~]{43,128}\z/))
        expect(first_verifier).not_to eq(second_verifier)
        expect(first_url).not_to include(first_verifier)
        expect(second_url).not_to include(second_verifier)
      end
    end

    context "when domain is not configured with an integration" do
      let(:email) { "foo@bar.com" }

      it "returns a failure result" do
        result = service.call

        expect(result).not_to be_success
        expect(result.error.messages.values.flatten).to include("domain_not_configured")
      end

      it "does not cache the state" do
        allow(Rails.cache).to receive(:write).and_call_original

        service.call

        expect(Rails.cache).not_to have_received(:write)
      end
    end

    context "with invite token" do
      subject(:service) { described_class.new(email:, invite_token: invite.token) }

      let(:invite) { create(:invite, email:) }

      it "returns an authorize url" do
        result = service.call

        expect(result).to be_success
        expect(result.url).to include(okta_integration.organization_name.downcase)
        expect(result.url).to include(okta_integration.client_id)
      end

      context "when invite email is different from the email" do
        let(:invite) { create(:invite, email: "foo@b.com") }

        it "returns a failure result" do
          result = service.call

          expect(result).not_to be_success
          expect(result.error.messages.values.flatten).to include("invite_email_mismatch")
        end

        it "does not cache the state" do
          allow(Rails.cache).to receive(:write).and_call_original

          service.call

          expect(Rails.cache).not_to have_received(:write)
        end
      end

      context "when pending invite does not exists" do
        let(:invite) { create(:invite, email:, status: :accepted) }

        it "returns a failure result" do
          result = service.call

          expect(result).not_to be_success
          expect(result.error.messages.values.flatten).to include("invite_not_found")
        end

        it "does not cache the state" do
          allow(Rails.cache).to receive(:write).and_call_original

          service.call

          expect(Rails.cache).not_to have_received(:write)
        end
      end
    end
  end
end
