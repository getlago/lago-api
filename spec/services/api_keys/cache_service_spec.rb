# frozen_string_literal: true

require "rails_helper"

RSpec.describe ApiKeys::CacheService, cache: :redis do
  subject(:cache_service) { described_class.new(auth_token, with_cache:) }

  let(:auth_token) { "token" }
  let(:with_cache) { false }

  describe "#cache_key" do
    it "returns the cache key" do
      expect(cache_service.cache_key).to eq("api_key/#{described_class::CACHE_KEY_VERSION}/token")
    end
  end

  describe "#expire_cache" do
    it "replaces the cached value with the invalidated marker" do
      Rails.cache.write(cache_service.cache_key, "cached")

      cache_service.expire_cache

      expect(Rails.cache.read(cache_service.cache_key)).to eq(described_class::INVALIDATED_MARKER)
    end
  end

  describe "INVALIDATED_MARKER" do
    it "reads as an expired cached key for the previous cache reader" do
      cache_json = JSON.parse(described_class::INVALIDATED_MARKER)
      api_key = ApiKey.instantiate(cache_json["api_key"].slice(*ApiKey.column_names))

      expect(api_key).to be_expired
    end
  end

  describe "#expire_all_cache" do
    let(:organization) { create(:organization, api_keys:) }
    let(:api_keys) { create_list(:api_key, 3) }

    it "invalidates all cached values" do
      allow(Rails.cache).to receive(:write)

      described_class.expire_all_cache(organization)

      expect(Rails.cache).to have_received(:write)
        .with(anything, described_class::INVALIDATED_MARKER, expires_in: described_class::INVALIDATED_MARKER_TTL)
        .exactly(3).times
    end

    it "also invalidates the keys minted for the AI agent" do
      member_key = ApiKeys::CreateMemberKeyService.call!(membership: create(:membership, organization:)).api_key
      allow(Rails.cache).to receive(:write)

      described_class.expire_all_cache(organization)

      expect(Rails.cache).to have_received(:write)
        .with("api_key/#{described_class::CACHE_KEY_VERSION}/#{member_key.value}", described_class::INVALIDATED_MARKER, anything)
    end
  end

  describe "#call" do
    let_it_be(:organization) { create_default(:organization) }
    let_it_be(:api_key) { create(:api_key) }
    let(:auth_token) { api_key.value }

    before { organization }

    it "returns the api_key and the organization" do
      expect(cache_service.call).to eq([api_key, organization])
    end

    context "when cache is enabled" do
      let(:with_cache) { true }

      before { Rails.cache.clear }

      it "returns the api_key and the organization and create the cache" do
        expect(cache_service.call).to eq([api_key, organization])

        expect(Rails.cache.read(cache_service.cache_key)).to be_present
      end

      context "when cache exists" do
        before { cache_service.call }

        it "returns the api_key and the organization" do
          expect(cache_service.call).to eq([api_key, organization])
        end
      end

      context "when the cache holds the invalidated marker" do
        before { cache_service.expire_cache }

        it "returns the api_key and the organization from the database without caching them" do
          expect(cache_service.call).to eq([api_key, organization])

          expect(Rails.cache.read(cache_service.cache_key)).to eq(described_class::INVALIDATED_MARKER)
        end
      end

      context "when the api key is revoked while a request is reading it" do
        include_context "with mocked security logger"

        let(:api_key) { create(:api_key) }
        let(:in_flight_request) { described_class.new(auth_token, with_cache: true) }

        before do
          create(:api_key)

          # Revoke the key after the in-flight request read it from the database, before it writes the cache.
          allow(in_flight_request).to receive(:fetch_from_database).and_wrap_original do |original|
            original.call.tap { revoke }
          end
        end

        context "with a destroyed api key" do
          let(:revoke) { ApiKeys::DestroyService.call(api_key) }

          it "does not cache the revoked api key" do
            expect(in_flight_request.call.first).to eq(api_key)

            expect(described_class.call(auth_token, with_cache: true)).to eq([nil, nil])
          end
        end

        context "with a rotated api key" do
          let(:revoke) { ApiKeys::RotateService.call(api_key:, params: {}) }

          it "does not cache the revoked api key" do
            expect(in_flight_request.call.first).to eq(api_key)

            expect(described_class.call(auth_token, with_cache: true)).to eq([nil, nil])
          end
        end
      end

      context "with an entry written before a column was added" do
        before do
          stale_organization = organization.attributes
            .except("self_serve", "environment", "production_organization_id", "activation_status")
          Rails.cache.write(cache_service.cache_key, {api_key: api_key.attributes, organization: stale_organization}.to_json)
        end

        it "reads the api_key and the organization from the database" do
          result = cache_service.call

          expect(result).to eq([api_key, organization])
          expect(result.last.environment).to eq("production")
          expect(result.last.activation_status).to eq("active")
          # The database answered: the entry is written again with the new columns.
          expect(JSON.parse(Rails.cache.read(cache_service.cache_key))["organization"])
            .to include("activation_status" => "active")
        end
      end

      context "with the key of a sandbox" do
        include_context "with self-serve enabled"

        let(:production) { create(:organization, :self_serve) }
        let(:sandbox) { create(:organization, :self_serve, :sandbox, production_organization: production) }
        let(:api_key) { create(:api_key, organization: sandbox) }
        let(:actor) { create(:user) }

        def queries_of(&)
          queries = []
          callback = ->(*, payload) { queries << payload[:sql] unless %w[SCHEMA TRANSACTION].include?(payload[:name]) }
          ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &)
          queries
        end

        def cached_lock
          described_class.call(auth_token, with_cache: true).last.sandbox_locked?
        end

        before { api_key }

        it "answers whether it is locked without any query once cached" do
          expect(cached_lock).to be(false)

          expect(queries_of { expect(cached_lock).to be(false) }).to be_empty
        end

        it "follows the deactivation and the reactivation of its production organization" do
          expect(cached_lock).to be(false)

          Organizations::DeactivateService.call!(organization: production, actor:, reason: "fraud", note: "Note")
          expect(cached_lock).to be(true)

          # Caches the locked copy, once the marker left by the deactivation is gone.
          Rails.cache.delete(cache_service.cache_key)
          expect(cached_lock).to be(true)
          expect(queries_of { expect(cached_lock).to be(true) }).to be_empty

          Organizations::ReactivateService.call!(organization: production.reload, actor:, note: "Cleared")
          expect(cached_lock).to be(false)
        end

        it "reads an entry written without the lock from the database, and caches it again with it" do
          Rails.cache.write(cache_service.cache_key,
            {api_key: api_key.attributes, organization: api_key.organization.attributes}.to_json)

          expect(cached_lock).to be(false)
          expect(JSON.parse(Rails.cache.read(cache_service.cache_key))).to include("sandbox_locked" => false)
        end
      end

      context "with an entry whose organization is null" do
        before do
          Rails.cache.write(cache_service.cache_key, {api_key: api_key.attributes, organization: nil}.to_json)
        end

        it "reads the api_key and the organization from the database" do
          expect(cache_service.call).to eq([api_key, organization])
        end
      end

      context "when an instance running the previous code revokes the cached api key" do
        include_context "with mocked security logger"

        let(:api_key) { create(:api_key) }

        before do
          create(:api_key)
          cache_service.call

          # What `expire_cache` of the previous release writes during a rolling deploy.
          api_key.touch(:expires_at) # rubocop:disable Rails/SkipsModelValidations
          Rails.cache.write("api_key/1/#{auth_token}", described_class::INVALIDATED_MARKER)
        end

        it "does not authenticate the revoked api key" do
          expect(described_class.call(auth_token, with_cache: true)).to eq([nil, nil])
        end
      end

      context "when cached value is expired" do
        let(:api_key) { create(:api_key, expires_at: Time.current - 10.minutes) }

        before do
          Rails.cache.write(cache_service.cache_key, {
            api_key: api_key.attributes,
            organization: organization.attributes
          }.to_json)
        end

        it "does not return the cache key and organization" do
          expect(cache_service.call).to eq([nil, nil])
        end
      end

      context "when the cached value was written by a release without member keys" do
        let(:membership) { create(:membership, organization:) }
        let(:api_key) { ApiKeys::CreateMemberKeyService.call!(membership:).api_key }

        before do
          Rails.cache.write(cache_service.cache_key, {
            api_key: api_key.attributes.except("membership_id"),
            organization: organization.attributes
          }.to_json)
        end

        it "reads the key from the database, with its membership" do
          expect(cache_service.call.first.membership_id).to eq(membership.id)
        end

        it "caches it again with its membership" do
          cache_service.call

          expect(JSON.parse(Rails.cache.read(cache_service.cache_key))["api_key"]["membership_id"]).to eq(membership.id)
        end
      end
    end
  end
end
