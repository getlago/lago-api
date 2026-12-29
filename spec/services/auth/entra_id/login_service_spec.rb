# frozen_string_literal: true

require "rails_helper"

RSpec.describe Auth::EntraId::LoginService, cache: :memory do
  include SsoIdTokenHelper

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

    it "protects the token request against private addresses and limits the responses to 1 MB" do
      service.call

      expect(LagoHttpClient::Client).to have_received(:new).with(
        "https://login.microsoftonline.com/#{entra_id_integration.tenant_id}/oauth2/v2.0/token",
        max_response_bytes: 1.megabyte,
        block_private_addresses: true
      )
      expect(LagoHttpClient::Client).to have_received(:new)
        .with("https://graph.microsoft.com/oidc/userinfo", max_response_bytes: 1.megabyte)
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

      context "when the state has no integration_id" do
        let(:cached_state) { {"email" => "foo@bar.com"} }

        it "logs the user in" do
          result = service.call

          expect(result).to be_success
          expect(result.user.email).to eq("foo@bar.com")
        end
      end

      context "when the state was issued for another integration" do
        let(:cached_state) { {"email" => "foo@bar.com", "integration_id" => create(:entra_id_integration, domain: "other.com").id} }

        it "returns state_not_found without calling the identity provider" do
          result = service.call

          expect(result).not_to be_success
          expect(result.error.messages).to eq({base: ["state_not_found"]})
          expect(lago_http_client).not_to have_received(:post_url_encoded)
          expect(lago_http_client).not_to have_received(:get)
          expect(Rails.cache.exist?(state)).to be(false)
        end
      end

      context "when the state was issued by the Okta authorize service" do
        let(:state) { Rack::Utils.parse_query(URI.parse(authorize_result.url).query)["state"] }
        let(:authorize_result) do
          create(:okta_integration, domain: "bar.com")
          Auth::Okta::AuthorizeService.call(email: "foo@bar.com")
        end
        let(:cached_state) { Rails.cache.read(state) }

        it "returns state_not_found without calling the identity provider" do
          result = service.call

          expect(result).not_to be_success
          expect(result.error.messages).to eq({base: ["state_not_found"]})
          expect(lago_http_client).not_to have_received(:post_url_encoded)
          expect(lago_http_client).not_to have_received(:get)
          expect(Rails.cache.exist?(state)).to be(false)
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

    context "when another callback deletes the state after this one read it" do
      before do
        allow(Rails.cache).to receive(:delete).and_call_original
        allow(Rails.cache).to receive(:delete).with(state).and_return(false)
      end

      it "returns state_not_found without calling the identity provider" do
        result = service.call

        expect(result).not_to be_success
        expect(result.error.messages).to eq({base: ["state_not_found"]})
        expect(lago_http_client).not_to have_received(:post_url_encoded)
        expect(lago_http_client).not_to have_received(:get)
      end
    end

    context "when two callbacks read the same state" do
      before do
        allow(Rails.cache).to receive(:read).and_call_original
        allow(Rails.cache).to receive(:read).with(state).and_return(cached_state)
      end

      it "completes one login and refuses the other" do
        first_result = service.call
        second_result = described_class.call(code:, state:)

        expect(first_result).to be_success
        expect(second_result).not_to be_success
        expect(second_result.error.messages).to eq({base: ["state_not_found"]})
        expect(lago_http_client).to have_received(:post_url_encoded).once
      end
    end

    context "when the state holds a code_verifier" do
      let(:cached_state) { {"email" => "foo@bar.com", "code_verifier" => "v" * 43} }

      it "sends it in the token request" do
        expect(service.call).to be_success
        expect(lago_http_client).to have_received(:post_url_encoded).with(hash_including(code_verifier: "v" * 43), {})
      end
    end

    context "when the state holds no usable code_verifier" do
      [
        ["a bare email", "foo@bar.com"],
        ["a Hash without the key", {"email" => "foo@bar.com"}],
        ["a blank code_verifier", {"email" => "foo@bar.com", "code_verifier" => ""}],
        ["a non-String code_verifier", {"email" => "foo@bar.com", "code_verifier" => 1}]
      ].each do |description, payload|
        context "with #{description}" do
          let(:cached_state) { payload }

          it "logs the user in without a code_verifier in the token request" do
            expect(service.call).to be_success
            expect(lago_http_client).to have_received(:post_url_encoded).with(hash_excluding(:code_verifier), {})
          end
        end
      end
    end

    context "when the state holds a state secret hash" do
      subject(:result) { described_class.call(code:, state:, state_secret:) }

      let(:cached_state) { {"email" => "foo@bar.com", "state_secret_hash" => state_secret_hash} }
      let(:state_secret_hash) { "0f007385b6f9d4b7eeb2748605afe1a984a0a3bfa3f014d09e2a784ce9e5cd1a" }
      let(:state_secret) { "A" * 43 }

      it "logs the user in with the matching secret" do
        expect(result).to be_success
        expect(result.user.email).to eq("foo@bar.com")
        expect(result.token).to be_present
      end

      context "when the secret has the maximum length" do
        let(:state_secret_hash) { "b6ac3cc10386331c765f04f041c147d0f278f2aed8eaa021e2d0057fc6f6ff9e" }
        let(:state_secret) { "A" * 128 }

        it "logs the user in" do
          expect(result).to be_success
        end
      end

      [
        ["nil", nil],
        ["empty", ""],
        ["wrong", "B" * 43],
        ["the hash itself", "0f007385b6f9d4b7eeb2748605afe1a984a0a3bfa3f014d09e2a784ce9e5cd1a"]
      ].each do |description, refused_secret|
        context "when the secret is #{description}" do
          let(:state_secret) { refused_secret }

          it "returns invalid_state_secret, consumes the state and creates no user" do
            expect(result).not_to be_success
            expect(result.error.messages).to eq({base: ["invalid_state_secret"]})
            expect(LagoHttpClient::Client).not_to have_received(:new)
            expect(Rails.cache.exist?(state)).to be(false)
            expect(User.where(email: "foo@bar.com")).to be_empty
            expect(entra_id_integration.organization.memberships).to be_empty

            retried_result = described_class.call(code:, state:, state_secret: "A" * 43)
            expect(retried_result.error.messages).to eq({base: ["state_not_found"]})
          end
        end
      end

      [
        ["is empty", "", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"],
        ["is over 128 characters", "A" * 129, "e7118c3a89bf814ded2ab232303565239253f59fdea93e27d0206e175492e3a7"]
      ].each do |description, refused_secret, matching_hash|
        context "when the secret #{description} and the state holds its hash" do
          let(:state_secret_hash) { matching_hash }
          let(:state_secret) { refused_secret }

          it "returns invalid_state_secret and creates no user" do
            expect(result).not_to be_success
            expect(result.error.messages).to eq({base: ["invalid_state_secret"]})
            expect(LagoHttpClient::Client).not_to have_received(:new)
            expect(Rails.cache.exist?(state)).to be(false)
            expect(User.where(email: "foo@bar.com")).to be_empty
            expect(entra_id_integration.organization.memberships).to be_empty
          end
        end
      end

      context "when the secret is wrong" do
        let(:state_secret) { "B" * 43 }

        it "compares the hashes in constant time" do
          allow(ActiveSupport::SecurityUtils).to receive(:secure_compare).and_call_original

          expect(result.error.messages).to eq({base: ["invalid_state_secret"]})
          expect(ActiveSupport::SecurityUtils).to have_received(:secure_compare)
            .with("412dc46cc9e3cb26f29f7c1415c556349af62904c5d15b0a2d8cfdc5cfa22b34", state_secret_hash)
        end
      end

      context "when the secret is wrong and the code is blank" do
        let(:state_secret) { "B" * 43 }
        let(:code) { "" }

        it "returns invalid_state_secret" do
          expect(result.error.messages).to eq({base: ["invalid_state_secret"]})
        end
      end

      context "when the state has no usable email" do
        let(:cached_state) { {"state_secret_hash" => state_secret_hash} }

        it "returns state_not_found" do
          expect(result.error.messages).to eq({base: ["state_not_found"]})
        end
      end
    end

    context "when the state holds no state secret hash" do
      [
        ["a bare email", "foo@bar.com"],
        ["a Hash without the key", {"email" => "foo@bar.com"}]
      ].each do |description, payload|
        context "with #{description}" do
          let(:cached_state) { payload }

          it "logs the user in without a secret" do
            expect(described_class.call(code:, state:)).to be_success
          end

          it "logs the user in and ignores a received secret" do
            expect(described_class.call(code:, state:, state_secret: "A" * 43)).to be_success
          end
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

    context "when a request to the identity provider fails" do
      before { allow(Rails.logger).to receive(:warn) }

      def provider_failure_log(endpoint, status: nil, provider_error_code: nil, error_class: nil)
        {
          message: "The request to the SSO provider failed",
          event: "sso_provider_request_failed",
          integration_id: entra_id_integration.id,
          organization_id: entra_id_integration.organization_id,
          endpoint:,
          status:,
          provider_error_code:,
          error_class:
        }.to_json
      end

      {"token" => :post_url_encoded, "userinfo" => :get}.each do |endpoint, request_method|
        {
          "an HTTP error" => [
            LagoHttpClient::HttpError.new("400", {error: "invalid_grant"}.to_json, URI("https://idp.example.com")),
            {status: "400", provider_error_code: "invalid_grant"}
          ],
          "a timeout" => [Net::ReadTimeout.new, {error_class: "Net::ReadTimeout"}],
          "a DNS error" => [SocketError.new("getaddrinfo"), {error_class: "SocketError"}],
          "a TLS error" => [OpenSSL::SSL::SSLError.new("handshake"), {error_class: "OpenSSL::SSL::SSLError"}],
          "an interrupted connection" => [IOError.new("closed stream"), {error_class: "IOError"}],
          "an unreachable network" => [Errno::ENETUNREACH.new, {error_class: "Errno::ENETUNREACH"}],
          "an exceeded time limit" => [Timeout::Error.new, {error_class: "Timeout::Error"}],
          "a malformed status line" => [Net::HTTPBadResponse.new("wrong status line"), {error_class: "Net::HTTPBadResponse"}],
          "a malformed header" => [Net::HTTPHeaderSyntaxError.new, {error_class: "Net::HTTPHeaderSyntaxError"}],
          "a protocol error" => [Net::ProtocolError.new, {error_class: "Net::ProtocolError"}],
          "a truncated compressed response" => [Zlib::BufError.new, {error_class: "Zlib::BufError"}],
          "an unparsable response" => [JSON::ParserError.new("foo@bar.com"), {error_class: "JSON::ParserError"}]
        }.each do |description, (error, logged_fields)|
          it "returns the request error, logs one warning and creates no user with #{description} on the #{endpoint} request" do
            allow(lago_http_client).to receive(request_method).and_raise(error)

            result = service.call

            expect(result).not_to be_success
            expect(result.error.messages[:base]).to eq(["entra_id_request_error"])
            expect(Rails.logger).to have_received(:warn).once.with(provider_failure_log(endpoint, **logged_fields))
            expect(User.where(email: "foo@bar.com")).not_to exist
          end
        end

        [[], nil, "foo@bar.com", 42].each do |response|
          it "returns the request error, logs one warning and creates no user when the #{endpoint} response is #{response.inspect}" do
            allow(lago_http_client).to receive(request_method).and_return(response)

            result = service.call

            expect(result).not_to be_success
            expect(result.error.messages[:base]).to eq(["entra_id_request_error"])
            expect(Rails.logger).to have_received(:warn).once
              .with(provider_failure_log(endpoint, error_class: "JSON::ParserError"))
            expect(User.where(email: "foo@bar.com")).not_to exist
          end
        end
      end

      it "returns the request error and logs one warning with a blocked address on the token request" do
        allow(lago_http_client).to receive(:post_url_encoded)
          .and_raise(LagoHttpClient::BlockedAddressError.new("idp.example.com"))

        result = service.call

        expect(result.error.messages[:base]).to eq(["entra_id_request_error"])
        expect(Rails.logger).to have_received(:warn).once
          .with(provider_failure_log("token", error_class: "LagoHttpClient::BlockedAddressError"))
      end

      {
        "an OAuth error" => ['{"error":"invalid_grant"}', "invalid_grant"],
        "an Okta error" => ['{"errorCode":"E0000011"}', "E0000011"],
        "a Microsoft Graph error" => ['{"error":{"code":"InvalidAuthenticationToken"}}', "InvalidAuthenticationToken"],
        "a dot and a hyphen in the error code" => ['{"error":"Request_Bad-Request.v2"}', "Request_Bad-Request.v2"],
        "an error code of 64 characters" => [{error: "a" * 64}.to_json, "a" * 64],
        "an error code of 65 characters" => [{error: "a" * 65}.to_json, nil],
        "an email as the error code" => ['{"error":"foo@bar.com"}', nil],
        "a line break after the error code" => ['{"error":"invalid_grant\\n"}', nil],
        "a number as the error code" => ['{"error":{"code":401}}', nil],
        "no error code" => ["{}", nil],
        "no body" => [nil, nil],
        "a body that is not JSON" => ["<html>foo@bar.com</html>", nil],
        "a JSON array" => ['["invalid_grant"]', nil],
        "invalid UTF-8 bytes in the error code" => ["{\"error\":\"invalid\xFF\"}".b, nil],
        "a body that cannot be converted to UTF-8" => ["\xD8\x00".dup.force_encoding("UTF-16BE"), nil]
      }.each do |description, (body, provider_error_code)|
        it "logs #{provider_error_code ? "the" : "an empty"} provider error code with #{description}" do
          error = LagoHttpClient::HttpError.new("401", body, URI("https://idp.example.com"))
          allow(lago_http_client).to receive(:post_url_encoded).and_raise(error)

          result = service.call

          expect(result.error.messages[:base]).to eq(["entra_id_request_error"])
          expect(Rails.logger).to have_received(:warn).once
            .with(provider_failure_log("token", status: "401", provider_error_code:))
        end
      end
    end

    context "with an ID token" do
      let(:cached_state) { {"email" => "foo@bar.com", "nonce" => "state-nonce-value"} }
      let(:tenant_url) { "https://login.microsoftonline.com/#{entra_id_integration.tenant_id}" }
      let(:claims) do
        {
          "iss" => "#{tenant_url}/v2.0",
          "aud" => entra_id_integration.client_id,
          "exp" => 5.minutes.from_now.to_i,
          "nonce" => "state-nonce-value",
          "sub" => "entra-user-sub"
        }
      end
      let(:id_token) { sign_sso_id_token(claims) }
      let(:entra_id_token_response) { {"access_token" => "access_token", "id_token" => id_token} }
      let(:entra_id_userinfo_response) { {"email" => "foo@bar.com", "sub" => "entra-user-sub"} }
      let(:discovery_response) { {body: {issuer: "#{tenant_url}/v2.0", jwks_uri: "#{tenant_url}/keys"}.to_json} }
      let(:discovery_request) do
        stub_request(:get, "#{tenant_url}/v2.0/.well-known/openid-configuration?appid=#{entra_id_integration.client_id}")
          .to_return(**discovery_response)
      end
      let(:keys_request) do
        stub_request(:get, "#{tenant_url}/keys")
          .to_return(body: {keys: [sso_public_jwk(sso_signing_key, kid: "key-1")]}.to_json)
      end
      let(:logged_events) { [] }

      before do
        allow(LagoHttpClient::Client).to receive(:new).and_call_original
        stub_request(:post, "#{tenant_url}/oauth2/v2.0/token").to_return(body: entra_id_token_response.to_json)
        stub_request(:get, "https://graph.microsoft.com/oidc/userinfo").to_return(body: entra_id_userinfo_response.to_json)
        discovery_request
        keys_request

        %i[info warn error].each do |level|
          allow(Rails.logger).to receive(level) do |message|
            logged_events << message if message.to_s.include?('"event":"sso_')
          end
        end
      end

      def expect_same_login(result)
        expect(result).to be_success
        expect(result.user.email).to eq("foo@bar.com")
        expect(result.user.memberships.active.where(organization: entra_id_integration.organization)).to exist
        expect(Utils::AuthToken.decode(token: result.token)).to include(
          "sub" => result.user.id,
          "login_method" => "entra_id",
          "sso_organization_id" => entra_id_integration.organization_id,
          "sso_issuer" => entra_id_integration.sso_issuer
        )
      end

      def expect_only_event(name, **fields)
        expect(logged_events).to eq([sso_event_log(name, entra_id_integration, **fields)])
      end

      it "completes the login and logs that the token is accepted" do
        expect_same_login(service.call)
        expect_only_event("sso_id_token_accepted", nonce_checked: true)
      end

      it "keeps the token out of the result" do
        expect(service.call.instance_values.to_s).not_to include(id_token)
      end

      %w[token userinfo].each do |endpoint|
        context "when the #{endpoint} response is over 1 MB" do
          before do
            if endpoint == "token"
              entra_id_token_response["padding"] = "a" * 1.megabyte
              stub_request(:post, "#{tenant_url}/oauth2/v2.0/token").to_return(body: entra_id_token_response.to_json)
            else
              entra_id_userinfo_response["padding"] = "a" * 1.megabyte
              stub_request(:get, "https://graph.microsoft.com/oidc/userinfo")
                .to_return(body: entra_id_userinfo_response.to_json)
            end
          end

          it "returns the request error and logs one warning" do
            expect(service.call.error.messages[:base]).to eq(["entra_id_request_error"])
            expect(User.where(email: "foo@bar.com")).not_to exist
            expect_only_event(
              "sso_provider_request_failed", endpoint:, status: nil, provider_error_code: nil,
              error_class: "LagoHttpClient::ResponseTooLargeError"
            )
          end
        end
      end

      context "when the discovery response is over 512 KB" do
        let(:discovery_response) { {body: {issuer: "#{tenant_url}/v2.0", padding: "a" * 512.kilobytes}.to_json} }

        it "completes the login and logs one warning" do
          expect_same_login(service.call)
          expect_only_event(
            "sso_provider_request_failed", endpoint: "discovery", status: nil, provider_error_code: nil,
            error_class: "LagoHttpClient::ResponseTooLargeError"
          )
        end
      end

      context "when the keys response is over 512 KB" do
        let(:keys_request) do
          stub_request(:get, "#{tenant_url}/keys").to_return(body: {keys: [], padding: "a" * 512.kilobytes}.to_json)
        end

        it "completes the login and logs one warning" do
          expect_same_login(service.call)
          expect_only_event(
            "sso_provider_request_failed", endpoint: "keys", status: nil, provider_error_code: nil,
            error_class: "LagoHttpClient::ResponseTooLargeError"
          )
        end
      end

      context "when the token response has no ID token" do
        let(:entra_id_token_response) { {"access_token" => "access_token"} }

        it "completes the login and logs the reason" do
          expect_same_login(service.call)
          expect_only_event("sso_id_token_refused", mode: "observed", reason: "missing")
        end
      end

      context "when the signature and every claim are wrong" do
        let(:id_token) { sign_sso_id_token({"iss" => "https://other.test"}, key: OpenSSL::PKey::RSA.new(2048)) }

        it "completes the login and logs the reason" do
          expect_same_login(service.call)
          expect_only_event("sso_id_token_refused", mode: "observed", reason: "signature")
        end
      end

      context "when the sub of the userinfo is different" do
        let(:entra_id_userinfo_response) { {"email" => "foo@bar.com", "sub" => "other-sub"} }

        it "completes the login and logs the reason" do
          expect_same_login(service.call)
          expect_only_event("sso_id_token_refused", mode: "observed", reason: "subject")
        end
      end

      context "when the discovery request fails" do
        let(:discovery_response) { {status: 500, body: "{}"} }

        it "completes the login and logs the failed request" do
          expect_same_login(service.call)
          expect_only_event(
            "sso_provider_request_failed",
            endpoint: "discovery",
            status: "500",
            provider_error_code: nil,
            error_class: nil
          )
        end
      end

      context "when the keys request exceeds the time limit" do
        let(:keys_request) do
          stub_request(:get, "#{tenant_url}/keys").to_return do
            sleep(1)
            {body: "{}"}
          end
        end

        before { stub_const("Auth::SsoProviderKeys::REQUESTS_TIME_LIMIT", 0.2) }

        it "completes the login and logs the abandoned request" do
          expect_same_login(service.call)
          expect_only_event(
            "sso_provider_request_failed",
            endpoint: "keys",
            status: nil,
            provider_error_code: nil,
            error_class: "Timeout::Error"
          )
        end
      end

      context "when the check raises an unexpected error" do
        before { allow(Auth::SsoProviderKeys).to receive(:new).and_raise(StandardError, "foo@bar.com") }

        it "completes the login and logs the class of the error" do
          expect_same_login(service.call)
          expect_only_event("sso_id_token_check_failed", error_class: "StandardError")
        end
      end

      {
        "a bare email" => "foo@bar.com",
        "a Hash without a nonce" => {"email" => "foo@bar.com"}
      }.each do |description, payload|
        context "when the state holds #{description}" do
          let(:cached_state) { payload }

          it "completes the login and logs that the nonce was not checked" do
            expect_same_login(service.call)
            expect_only_event("sso_id_token_accepted", nonce_checked: false)
          end

          context "when the audience is wrong" do
            let(:claims) { super().merge("aud" => "other-client") }

            it "completes the login and logs the reason" do
              expect_same_login(service.call)
              expect_only_event("sso_id_token_refused", mode: "observed", reason: "audience")
            end
          end
        end
      end

      context "when the login method is not allowed" do
        before { entra_id_integration.organization.disable_entra_id_authentication! }

        it "returns the same error and logs that the token is accepted" do
          expect(service.call.error.messages).to eq({entra_id: ["login_method_not_authorized"]})
          expect_only_event("sso_id_token_accepted", nonce_checked: true)
        end
      end

      context "when the userinfo email is different" do
        let(:entra_id_userinfo_response) { {"email" => "foo@test.com", "sub" => "entra-user-sub"} }

        it "refuses the callback without checking the token" do
          result = service.call

          expect(result.error.messages).to eq({base: ["entra_id_userinfo_error"]})
          expect(logged_events).to be_empty
          expect(discovery_request).not_to have_been_requested
          expect(keys_request).not_to have_been_requested
        end
      end
    end
  end
end
