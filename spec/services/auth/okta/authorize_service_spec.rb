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

      it "caches the email and the integration id in a Hash under the state for 90 seconds" do
        result = service.call
        state = Rack::Utils.parse_query(URI.parse(result.url).query)["state"]

        expect(Rails.cache).to have_received(:write).with(
          state,
          {"email" => email, "integration_id" => okta_integration.id},
          expires_in: 90.seconds
        )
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
