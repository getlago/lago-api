# frozen_string_literal: true

require "rails_helper"

RSpec.describe ScimTokens::CreateService do
  subject(:result) { described_class.call(organization:, name:, expires_at:) }

  include_context "with mocked security logger"

  let(:organization) { create(:organization, premium_integrations:) }
  let(:premium_integrations) { ["scim"] }
  let(:name) { "Okta provisioning" }
  let(:expires_at) { nil }

  context "with a premium license", :premium do
    it "creates a token and returns its plaintext once" do
      expect { result }.to change(organization.scim_tokens, :count).by(1)

      expect(result).to be_success
      scim_token = result.scim_token
      expect(scim_token).to be_persisted
      expect(scim_token.name).to eq(name)
      expect(scim_token.expires_at).to be_nil

      match = ScimToken::TOKEN_FORMAT.match(scim_token.token)
      expect(match[1]).to eq(scim_token.id)
      expect(ScimToken.find(scim_token.id).value).to eq(ScimToken.digest(match[2]))
      expect(ScimToken.authenticate(scim_token.token)).to eq(scim_token)
    end

    it_behaves_like "produces a security log", "scim_token.created" do
      before { result }
    end

    it "logs the name and expiry only" do
      scim_token = result.scim_token

      expect(security_logger).to have_received(:produce).with(
        organization:,
        log_type: "scim_token",
        log_event: "scim_token.created",
        resources: {name:, expires_at: nil}
      )

      secret = ScimToken::TOKEN_FORMAT.match(scim_token.token)[2]
      expect(security_logger).to have_received(:produce) do |**args|
        logged = args.to_s
        expect(logged).not_to include(scim_token.token)
        expect(logged).not_to include(secret)
        expect(logged).not_to include(scim_token.value)
      end
    end

    context "with a future expires_at" do
      let(:expires_at) { 1.month.from_now.change(usec: 0) }

      it "stores the expiry and logs it in ISO 8601" do
        expect(result).to be_success
        expect(result.scim_token.expires_at).to eq(expires_at)

        expect(security_logger).to have_received(:produce).with(
          hash_including(resources: {name:, expires_at: expires_at.iso8601})
        )
      end
    end

    context "with expires_at in the past" do
      let(:expires_at) { 1.second.ago }

      it "returns a validation failure without creating a token" do
        expect { result }.not_to change(ScimToken, :count)

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages).to eq(expires_at: ["value_is_invalid"])
      end

      it_behaves_like "does not produce a security log" do
        before { result }
      end
    end

    context "with expires_at equal to now" do
      let(:expires_at) { Time.current }

      it "returns a validation failure" do
        freeze_time do
          expect(result).not_to be_success
          expect(result.error.messages).to eq(expires_at: ["value_is_invalid"])
        end
      end
    end

    context "with a blank name" do
      let(:name) { "" }

      it "returns a validation failure without creating a token" do
        expect { result }.not_to change(ScimToken, :count)

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages).to eq(name: ["value_is_mandatory"])
      end

      it_behaves_like "does not produce a security log" do
        before { result }
      end
    end

    context "without the scim premium integration" do
      let(:premium_integrations) { [] }

      it "returns premium_integration_missing" do
        expect { result }.not_to change(ScimToken, :count)

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("premium_integration_missing")
      end

      it_behaves_like "does not produce a security log" do
        before { result }
      end
    end

    context "with a sandbox organization" do
      let(:production) { create(:organization) }
      let(:organization) { create(:organization, :sandbox, production_organization: production, premium_integrations:) }

      it "returns sandbox_managed_by_production" do
        expect { result }.not_to change(ScimToken, :count)

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("sandbox_managed_by_production")
      end

      it_behaves_like "does not produce a security log" do
        before { result }
      end
    end
  end

  context "without a premium license" do
    it "returns premium_integration_missing" do
      expect { result }.not_to change(ScimToken, :count)

      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("premium_integration_missing")
    end

    it_behaves_like "does not produce a security log" do
      before { result }
    end
  end
end
