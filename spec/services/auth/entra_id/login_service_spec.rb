# frozen_string_literal: true

require "rails_helper"

RSpec.describe Auth::EntraId::LoginService, cache: :memory do
  let(:service) { described_class.new(code:, state:) }
  let(:entra_id_integration) { create(:entra_id_integration, domain: "bar.com") }
  let(:lago_http_client) { instance_double(LagoHttpClient::Client) }
  let(:entra_id_token_response) { {"access_token" => "access_token"} }
  let(:entra_id_userinfo_response) { {"email" => "foo@bar.com"} }
  let(:state) { SecureRandom.uuid }
  let(:code) { "code" }
  let(:cached_state) { "foo@bar.com" }

  before do
    entra_id_integration

    Rails.cache.write(state, cached_state) if state.present?

    if entra_id_integration
      entra_id_integration.organization.premium_integrations << "entra_id"
      entra_id_integration.organization.save!
      entra_id_integration.organization.enable_entra_id_authentication!
    end

    allow(LagoHttpClient::Client).to receive(:new).and_return(lago_http_client)
    allow(lago_http_client).to receive(:post_url_encoded).and_return(entra_id_token_response)
    allow(lago_http_client).to receive(:get).and_return(entra_id_userinfo_response)
  end

  describe "#call", :premium do
    before { allow(UserDevices::RegisterService).to receive(:call!) }

    it "registers the user device" do
      result = service.call

      expect(UserDevices::RegisterService).to have_received(:call!).with(user: result.user)
    end

    it "protects the token request against private addresses" do
      service.call

      expect(LagoHttpClient::Client).to have_received(:new).with(
        "https://login.microsoftonline.com/#{entra_id_integration.tenant_id}/oauth2/v2.0/token",
        block_private_addresses: true
      )
    end

    it "creates user, membership and authenticate user" do
      result = service.call

      expect(result).to be_success
      expect(result.user.email).to eq("foo@bar.com")
      expect(result.token).to be_present

      decoded = Utils::AuthToken.decode(token: result.token)
      expect(decoded["login_method"]).to eq(Organizations::AuthenticationMethods::ENTRA_ID)
      expect(decoded["sso_organization_id"]).to eq(entra_id_integration.organization_id)
      expect(decoded["sso_issuer"]).to eq(entra_id_integration.sso_issuer)
    end

    context "with the organization lock" do
      before { allow(Organizations::SandboxLockService).to receive(:call!).and_call_original }

      it "adds the new member under it" do
        service.call

        expect(Organizations::SandboxLockService).to have_received(:call!).with(organization: entra_id_integration.organization)
      end
    end

    context "when the integration organization has a sandbox" do
      let(:sandbox) { create(:organization, :sandbox, production_organization: entra_id_integration.organization) }

      before { sandbox }

      it "does not add the new member to the sandbox" do
        result = service.call

        expect(result).to be_success
        expect(sandbox.memberships).to be_empty
      end
    end

    context "when the integration organization is a sandbox" do
      let(:entra_id_integration) do
        create(:entra_id_integration, domain: "bar.com", organization: create(:organization, :sandbox))
      end

      it "refuses the sign-in without creating the user" do
        result = service.call

        expect(result.error.code).to eq("sandbox_managed_by_production")
        expect(User.where(email: "foo@bar.com")).to be_empty
        expect(Membership.where(organization: entra_id_integration.organization)).to be_empty
      end

      context "when the user is already a member of it" do
        let(:user) { create(:user, email: "foo@bar.com") }

        before { create(:membership, user:, organization: entra_id_integration.organization) }

        it "signs them in" do
          result = service.call

          expect(result).to be_success
          expect(result.user).to eq(user)
        end
      end
    end

    context "when code is not provided" do
      let(:code) { nil }

      it "returns error" do
        result = service.call

        expect(result).not_to be_success
        expect(result.error.messages).to eq({base: ["code_not_found"]})
      end
    end

    context "when state is not provided" do
      let(:state) { nil }

      it "returns error" do
        result = service.call
        expect(result).not_to be_success
        expect(result.error.messages).to eq({base: ["state_not_found"]})
      end
    end

    context "when the state does not have the issued format" do
      [
        ["a value that is not a UUID", "not-a-uuid"],
        ["a UUID followed by a newline", "7f3c1c1e-3f0b-4f43-9a55-0d8f5f6b2a10\n"],
        ["an invalid UTF-8 string", "\xFF"]
      ].each do |description, value|
        context "with #{description}" do
          let(:service) { described_class.new(code:, state: value) }

          before do
            allow(Rails.cache).to receive(:read).and_call_original
            allow(Rails.cache).to receive(:delete).and_call_original
          end

          it "returns state_not_found without using the cache" do
            result = service.call

            expect(result).not_to be_success
            expect(result.error.messages).to eq({base: ["state_not_found"]})
            expect(Rails.cache).not_to have_received(:read)
            expect(Rails.cache).not_to have_received(:delete)
          end
        end
      end
    end

    context "when the state was issued by the authorize service" do
      let(:state) { Rack::Utils.parse_query(URI.parse(authorize_result.url).query)["state"] }
      let(:authorize_result) { Auth::EntraId::AuthorizeService.call(email: "foo@bar.com") }
      let(:cached_state) { Rails.cache.read(state) }

      it "logs the user in" do
        result = service.call

        expect(result).to be_success
        expect(result.user.email).to eq("foo@bar.com")
      end
    end

    context "when the state holds a bare email (previous format)" do
      let(:cached_state) { "foo@bar.com" }

      it "logs the user in" do
        result = service.call

        expect(result).to be_success
        expect(result.user.email).to eq("foo@bar.com")
        expect(result.user.memberships.where(organization: entra_id_integration.organization)).to exist

        decoded = Utils::AuthToken.decode(token: result.token)
        expect(decoded["login_method"]).to eq(Organizations::AuthenticationMethods::ENTRA_ID)
        expect(decoded["sso_organization_id"]).to eq(entra_id_integration.organization_id)
        expect(decoded["sso_issuer"]).to eq(entra_id_integration.sso_issuer)
      end
    end

    context "when the state holds a Hash with the email" do
      let(:cached_state) { {"email" => "foo@bar.com", "integration_id" => entra_id_integration.id} }

      it "logs the user in" do
        result = service.call

        expect(result).to be_success
        expect(result.user.email).to eq("foo@bar.com")
        expect(result.user.memberships.where(organization: entra_id_integration.organization)).to exist

        decoded = Utils::AuthToken.decode(token: result.token)
        expect(decoded["login_method"]).to eq(Organizations::AuthenticationMethods::ENTRA_ID)
        expect(decoded["sso_organization_id"]).to eq(entra_id_integration.organization_id)
        expect(decoded["sso_issuer"]).to eq(entra_id_integration.sso_issuer)
      end

      context "when the integration_id of the state names another integration" do
        let(:cached_state) { {"email" => "foo@bar.com", "integration_id" => create(:entra_id_integration, domain: "other.com").id} }

        it "ignores the integration_id of the state and resolves the integration from the email domain" do
          result = service.call

          expect(result).to be_success

          decoded = Utils::AuthToken.decode(token: result.token)
          expect(decoded["sso_organization_id"]).to eq(entra_id_integration.organization_id)
          expect(decoded["sso_issuer"]).to eq(entra_id_integration.sso_issuer)
        end
      end
    end

    context "when the state was already used" do
      it "refuses a second login with the bare email state" do
        expect(service.call).to be_success
        expect(Rails.cache.read(state)).to be_nil

        result = described_class.call(code:, state:)

        expect(result).not_to be_success
        expect(result.error.messages).to eq({base: ["state_not_found"]})
      end

      context "with the Hash state" do
        let(:cached_state) { {"email" => "foo@bar.com", "integration_id" => entra_id_integration.id} }

        it "refuses a second login" do
          expect(service.call).to be_success
          expect(Rails.cache.read(state)).to be_nil

          result = described_class.call(code:, state:)

          expect(result).not_to be_success
          expect(result.error.messages).to eq({base: ["state_not_found"]})
        end
      end
    end

    context "when the state Hash has no usable email" do
      [
        ["no email", {"integration_id" => "x"}],
        ["a blank email", {"email" => ""}],
        ["a non-String email", {"email" => 1}]
      ].each do |description, payload|
        context "with #{description}" do
          let(:cached_state) { payload }

          it "returns state_not_found and consumes the state" do
            result = service.call

            expect(result).not_to be_success
            expect(result.error.messages).to eq({base: ["state_not_found"]})
            expect(Rails.cache.exist?(state)).to be(false)
          end
        end
      end
    end

    context "when the cached state is neither a Hash nor a String" do
      let(:cached_state) { ["foo@bar.com"] }

      it "returns state_not_found and consumes the state" do
        result = service.call

        expect(result).not_to be_success
        expect(result.error.messages).to eq({base: ["state_not_found"]})
        expect(Rails.cache.exist?(state)).to be(false)
      end
    end

    context "when the state is a JSON String" do
      ["{\"email\":\"foo@bar.com\"}", "[1]", "123", "\"foo@bar.com\""].each do |raw|
        context "with #{raw}" do
          let(:cached_state) { raw }

          it "reads it as a bare email and fails on the domain check" do
            result = service.call

            expect(result).not_to be_success
            expect(result.error.messages).to eq({base: ["domain_not_configured"]})
            expect(Rails.cache.exist?(state)).to be(false)
          end
        end
      end
    end

    context "when the state looks like JSON but does not parse" do
      ["{not json", "{\"email\":\"foo@bar.com\""].each do |raw|
        context "with #{raw}" do
          let(:cached_state) { raw }

          it "reads it as a bare email and fails on the domain check" do
            result = service.call

            expect(result).not_to be_success
            expect(result.error.messages).to eq({base: ["domain_not_configured"]})
            expect(Rails.cache.exist?(state)).to be(false)
          end
        end
      end
    end

    context "when the login method is not allowed" do
      let(:user) { create(:user, email: "foo@bar.com") }
      let(:membership) { create(:membership, user:, organization: entra_id_integration.organization) }

      before { entra_id_integration.organization.disable_entra_id_authentication! }

      it "returns error" do
        result = service.call

        expect(result).not_to be_success
        expect(result.error.messages).to match(entra_id: ["login_method_not_authorized"])
      end
    end

    context "when the integration organization disallows the login method but another membership allows it" do
      let(:user) { create(:user, email: "foo@bar.com") }

      let(:other_organization) { create(:organization, authentication_methods: %w[email_password entra_id]) }

      before do
        create(:membership, user:, organization: entra_id_integration.organization)
        create(:membership, user:, organization: other_organization)
        entra_id_integration.organization.disable_entra_id_authentication!
      end

      it "refuses the login" do
        result = service.call

        expect(result).not_to be_success
        expect(result.error.messages).to match(entra_id: ["login_method_not_authorized"])
        expect(result.token).to be_nil
      end

      context "when both organizations keep cross-organization SSO sessions" do
        before do
          entra_id_integration.organization.enable_feature_flag!(:sso_cross_organization_sessions)
          other_organization.enable_feature_flag!(:sso_cross_organization_sessions)
        end

        it "logs the user in" do
          result = service.call

          expect(result).to be_success
          expect(result.token).to be_present
          expect(other_organization.accessible_by_session?(**Utils::AuthToken.decode(token: result.token).slice("login_method", "sso_organization_id", "sso_issuer").symbolize_keys)).to be(true)
        end
      end
    end

    context "when domain is not configured with an integration" do
      let(:entra_id_integration) { nil }

      it "returns error" do
        result = service.call

        expect(result).not_to be_success
        expect(result.error.messages.values.flatten).to include("domain_not_configured")
      end
    end

    context "when userinfo email is different from the state one" do
      let(:entra_id_userinfo_response) { {"email" => "foo@test.com"} }

      it "returns error" do
        result = service.call

        expect(result).not_to be_success
        expect(result.error.messages.values.flatten).to include("entra_id_userinfo_error")
      end
    end

    context "when userinfo has no email but a matching preferred_username" do
      let(:entra_id_userinfo_response) { {"preferred_username" => "foo@bar.com"} }

      it "authenticates the user" do
        result = service.call

        expect(result).to be_success
        expect(result.user.email).to eq("foo@bar.com")
      end
    end

    context "when userinfo email casing differs from the state one" do
      let(:entra_id_userinfo_response) { {"email" => "Foo@Bar.com"} }

      it "authenticates the user" do
        result = service.call

        expect(result).to be_success
        expect(result.user.email).to eq("foo@bar.com")
      end
    end

    context "when userinfo has neither email nor preferred_username" do
      let(:entra_id_userinfo_response) { {} }

      it "returns error" do
        result = service.call

        expect(result).not_to be_success
        expect(result.error.messages.values.flatten).to include("entra_id_userinfo_error")
      end
    end

    context "when the email domain is an additional domain of the integration" do
      let(:entra_id_integration) { create(:entra_id_integration, domain: "bosch.com", additional_domains: ["bar.com"]) }

      it "authenticates the user against that integration" do
        result = service.call

        expect(result).to be_success
        expect(result.user.email).to eq("foo@bar.com")
        expect(result.user.memberships.pluck(:organization_id)).to eq([entra_id_integration.organization_id])
      end
    end

    context "when an existing user is stored composed and the typed email is decomposed" do
      let!(:user) { create(:user, email: "jo\u00E3o@bar.com") }
      let(:entra_id_userinfo_response) { {"email" => "Joa\u0303o@bar.com"} }

      before do
        Rails.cache.write(state, "Joa\u0303o@bar.com")
        create(:membership, user:, organization: entra_id_integration.organization)
      end

      it "signs in the existing user instead of creating a new one" do
        result = nil

        expect { result = service.call }.not_to change(User, :count)
        expect(result.user).to eq(user)
      end
    end

    context "when an existing user differs from the typed email only by casing" do
      let!(:user) { create(:user, email: "Foo@Bar.com") }

      before { create(:membership, user:, organization: entra_id_integration.organization) }

      it "signs in the existing user instead of creating a new one" do
        result = nil

        expect { result = service.call }.not_to change(User, :count)
        expect(result.user).to eq(user)
      end
    end

    context "when users exist with the typed casing and with another casing" do
      let!(:exact_user) { create(:user, email: "foo@bar.com") }

      before do
        create(:user, email: "FOO@bar.com", created_at: 1.year.ago)
        create(:membership, user: exact_user, organization: entra_id_integration.organization)
      end

      it "signs in the user with the exact casing" do
        expect(service.call.user).to eq(exact_user)
      end
    end

    context "when user already exists" do
      let(:user) { create(:user, email: "foo@bar.com") }

      before { create(:membership, user:, organization: entra_id_integration.organization) }

      it "does not create a new user" do
        expect { service.call }.not_to change(User, :count)
      end
    end

    context "with an open self-serve signup for the address" do
      let(:pending_signup) { create(:pending_signup, email: "foo@bar.com") }

      before { pending_signup }

      it "closes it and drops its password digest" do
        expect(service.call).to be_success
        expect(pending_signup.reload).to have_attributes(closed_at: be_present, password_digest: nil)
      end
    end

    context "when another request holds the address", transaction: false do
      before { stub_const("BaseLockService::ACQUIRE_LOCK_TIMEOUT", 0.seconds) }

      it "creates no user" do
        with_email_lock("foo@bar.com") do
          expect(service.call.error.code).to eq("lock_acquisition_failed")
        end

        expect(User.where(email: "foo@bar.com")).not_to exist
      end
    end

    context "when an existing user is not a member of the integration organization" do
      let(:user) { create(:user, email: "foo@bar.com") }

      before { create(:membership, user:) }

      it "refuses the login without adding the user to the organization" do
        result = nil

        expect { result = service.call }.not_to change(Membership, :count)
        expect(result).not_to be_success
        expect(result.error.messages[:entra_id]).to eq(["login_method_not_authorized"])
        expect(result.token).to be_nil
      end

      context "when the integration organization keeps cross-organization SSO sessions" do
        before { entra_id_integration.organization.enable_feature_flag!(:sso_cross_organization_sessions) }

        it "logs the user in and adds them to the organization" do
          result = service.call

          expect(result).to be_success
          expect(result.token).to be_present
          expect(user.memberships.active.where(organization: entra_id_integration.organization)).to exist
        end
      end
    end

    context "when an existing user only belongs to an organization whose integration has the same issuer" do
      let(:user) { create(:user, email: "foo@bar.com") }
      let(:other_organization) { create(:organization, authentication_methods: %w[email_password entra_id]) }

      before do
        create(:entra_id_integration, organization: other_organization, domain: "baz.com", tenant_id: entra_id_integration.tenant_id)
        create(:membership, user:, organization: other_organization)
      end

      it "logs the user in, as after accepting that organization's invite" do
        result = service.call

        expect(result).to be_success
        expect(result.token).to be_present
      end
    end

    context "when an existing user's membership of the integration organization is revoked" do
      let(:user) { create(:user, email: "foo@bar.com") }

      before { create(:membership, :revoked, user:, organization: entra_id_integration.organization) }

      it "refuses the login without adding the user back" do
        result = service.call

        expect(result).not_to be_success
        expect(result.token).to be_nil
        expect(user.memberships.active).to be_empty
      end
    end

    context "when membership already exists" do
      let(:user) { create(:user, email: "foo@bar.com") }
      let(:membership) { create(:membership, user:, organization: entra_id_integration.organization) }

      before { membership }

      it "does not create a new membership" do
        expect { service.call }.not_to change(Membership, :count)
      end
    end
  end
end
