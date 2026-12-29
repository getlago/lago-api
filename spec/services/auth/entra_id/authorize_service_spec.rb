# frozen_string_literal: true

require "rails_helper"

RSpec.describe Auth::EntraId::AuthorizeService do
  subject(:service) { described_class.new(email:) }

  let(:organization) { create(:organization) }
  let(:entra_id_integration) { create(:entra_id_integration) }
  let(:email) { "foo@#{entra_id_integration.domain}" }

  before { entra_id_integration }

  describe "#authorize" do
    it "returns an authorize url" do
      result = service.call

      expect(result).to be_success
      expect(result.url).to include("login.microsoftonline.com")
      expect(result.url).to include(entra_id_integration.tenant_id)
      expect(result.url).to include(entra_id_integration.client_id)
    end

    context "when caching the state" do
      before { allow(Rails.cache).to receive(:write).and_call_original }

      it "caches the email, the integration id, the code verifier and the nonce in a Hash under the state for 90 seconds" do
        result = service.call
        state = Rack::Utils.parse_query(URI.parse(result.url).query)["state"]

        expect(Rails.cache).to have_received(:write).with(
          state,
          {
            "email" => email,
            "integration_id" => entra_id_integration.id,
            "code_verifier" => an_instance_of(String),
            "nonce" => an_instance_of(String)
          },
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

    context "when the email domain is an additional domain of the integration" do
      let(:entra_id_integration) { create(:entra_id_integration, domain: "bosch.com", additional_domains: ["de.bosch.com"]) }
      let(:email) { "Michael.Kolb3@DE.bosch.com" }

      it "returns the authorize url of that integration" do
        result = service.call

        expect(result).to be_success
        expect(result.url).to include(entra_id_integration.tenant_id)
      end
    end

    context "when integrations exist whose primary domains differ only by casing" do
      let(:entra_id_integration) { build(:entra_id_integration, domain: "example.com") }
      let(:upper_integration) { build(:entra_id_integration, domain: "Example.com") }

      before do
        upper_integration.save!(validate: false)
        entra_id_integration.save!(validate: false)
      end

      it "routes each spelling to the integration with the exact domain" do
        lower_result = described_class.call(email: "foo@example.com")
        upper_result = described_class.call(email: "foo@Example.com")

        expect(lower_result.entra_id_integration).to eq(entra_id_integration)
        expect(upper_result.entra_id_integration).to eq(upper_integration)
      end

      it "falls back to the oldest case-insensitive match for another spelling" do
        result = described_class.call(email: "foo@EXAMPLE.COM")

        expect(result.entra_id_integration).to eq(upper_integration)
      end
    end

    context "when reading the cached nonce", cache: :memory do
      def authorize
        url_params = Rack::Utils.parse_query(URI.parse(described_class.call(email:).url).query)

        [url_params, Rails.cache.read(url_params["state"])["nonce"]]
      end

      it "sends the nonce of the state, a new one for each authorize" do
        first_params, first_nonce = authorize
        second_params, second_nonce = authorize

        expect(first_params["nonce"]).to eq(first_nonce)
        expect(second_params["nonce"]).to eq(second_nonce)
        expect([first_nonce, second_nonce]).to all(match(/\A[A-Za-z0-9\-_]{43,}\z/))
        expect(first_nonce).not_to eq(second_nonce)
      end

      it "reads the nonce back when the state is consumed" do
        url_params, nonce = authorize

        expect(service.send(:consume_sso_state, url_params["state"])).to eq(email)
        expect(service.send(:sso_nonce)).to eq(nonce)
      end
    end

    context "with a state secret hash", cache: :memory do
      subject(:result) { described_class.call(email:, invite_token:, state_secret_hash:) }

      let(:invite_token) { nil }
      let(:state_secret_hash) { "0f007385b6f9d4b7eeb2748605afe1a984a0a3bfa3f014d09e2a784ce9e5cd1a" }
      let(:cached_state) { Rails.cache.read(Rack::Utils.parse_query(URI.parse(result.url).query)["state"]) }

      it "stores the hash in the state and keeps it out of the url" do
        expect(result).to be_success
        expect(cached_state).to match(
          "email" => email,
          "integration_id" => entra_id_integration.id,
          "code_verifier" => an_instance_of(String),
          "nonce" => an_instance_of(String),
          "state_secret_hash" => state_secret_hash
        )
        expect(result.url).not_to include(state_secret_hash)
      end

      context "with an invite token" do
        let(:invite_token) { create(:invite, email:).token }

        it "stores the hash in the state" do
          expect(result).to be_success
          expect(cached_state["state_secret_hash"]).to eq(state_secret_hash)
        end
      end

      context "when the hash is nil" do
        let(:state_secret_hash) { nil }

        it "stores a state without the key" do
          expect(result).to be_success
          expect(cached_state.keys).to eq(%w[email integration_id code_verifier nonce])
        end
      end

      [
        ["empty", ""],
        ["63 characters long", "a" * 63],
        ["65 characters long", "a" * 65],
        ["in upper case", "A" * 64],
        ["not hexadecimal", "g" * 64],
        ["followed by a newline", "#{"a" * 64}\n"],
        ["preceded by another line", "b\n#{"a" * 64}"],
        ["not valid UTF-8", "\xff" * 64]
      ].each do |description, malformed_hash|
        context "when the hash is #{description}" do
          let(:state_secret_hash) { malformed_hash }

          before { allow(Rails.cache).to receive(:write).and_call_original }

          it "returns invalid_state_secret_hash without a url and caches nothing" do
            expect(result).not_to be_success
            expect(result.error.messages).to eq({base: ["invalid_state_secret_hash"]})
            expect(result.url).to be_nil
            expect(Rails.cache).not_to have_received(:write)
          end
        end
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
        expect(result.url).to include(entra_id_integration.tenant_id)
        expect(result.url).to include(entra_id_integration.client_id)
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
