# frozen_string_literal: true

require "rails_helper"

RSpec.describe ScimToken do
  subject(:scim_token) { build(:scim_token) }

  it { expect(described_class).to be_soft_deletable }

  describe "associations" do
    it do
      expect(scim_token).to belong_to(:organization)
    end
  end

  describe "validations" do
    it do
      expect(scim_token).to validate_presence_of(:name)
    end

    it "requires a value once created, as creation generates it" do
      expect(create(:scim_token)).to validate_presence_of(:value)
    end
  end

  describe "value uniqueness" do
    let(:existing) { create(:scim_token) }

    def insert_duplicate
      described_class.insert_all!([ # rubocop:disable Rails/SkipsModelValidations
        {
          organization_id: existing.organization_id,
          name: "duplicate",
          value: existing.value,
          created_at: Time.current,
          updated_at: Time.current
        }
      ])
    end

    it "rejects a second kept token with the same value" do
      expect { insert_duplicate }.to raise_error(ActiveRecord::RecordNotUnique)
    end

    it "allows the same value when the existing token is discarded" do
      existing.discard!

      expect { insert_duplicate }.to change(described_class.with_discarded, :count).by(1)
    end
  end

  describe "token generation" do
    let(:scim_token) { create(:scim_token) }

    it "stores only the SHA-256 digest of the secret" do
      secret = described_class::TOKEN_FORMAT.match(scim_token.token)[2]

      expect(scim_token.value).to match(/\A\h{64}\z/)
      expect(scim_token.value).to eq(OpenSSL::Digest::SHA256.hexdigest(secret))
      expect(scim_token.value).not_to eq(scim_token.token)
      expect(scim_token.value).not_to include(secret)
    end

    it "returns a plaintext token that embeds the id" do
      match = described_class::TOKEN_FORMAT.match(scim_token.token)

      expect(scim_token.token).to start_with(described_class::TOKEN_PREFIX)
      expect(match[1]).to eq(scim_token.id)
    end

    it "does not expose the plaintext on a reloaded record" do
      expect(described_class.find(scim_token.id).token).to be_nil
    end

    it "keeps an id given by the caller" do
      id = SecureRandom.uuid

      expect(create(:scim_token, id:).token).to start_with("#{described_class::TOKEN_PREFIX}#{id}_")
    end

    it "generates a new secret for each token" do
      other = create(:scim_token, organization: scim_token.organization)

      expect(other.value).not_to eq(scim_token.value)
    end

    it "does not change the digest on update" do
      expect { scim_token.update!(name: "renamed") }.not_to change { scim_token.reload.value }
    end
  end

  describe ".authenticate" do
    let(:scim_token) { create(:scim_token) }

    before { scim_token }

    def count_queries
      queries = 0
      counter = ->(*, payload) { queries += 1 unless payload[:name] == "SCHEMA" || payload[:cached] }
      result = ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { yield }
      [result, queries]
    end

    it "returns the record for its token" do
      expect(described_class.authenticate(scim_token.token)).to eq(scim_token)
    end

    it "returns nil for a wrong secret on a known id" do
      token = "#{described_class::TOKEN_PREFIX}#{scim_token.id}_#{SecureRandom.urlsafe_base64(32)}"

      expect(described_class.authenticate(token)).to be_nil
    end

    it "returns nil for an unknown id" do
      token = scim_token.token.sub(scim_token.id, SecureRandom.uuid)

      expect(described_class.authenticate(token)).to be_nil
    end

    it "returns nil for an expired token" do
      freeze_time
      scim_token.update!(expires_at: Time.current)

      expect(described_class.authenticate(scim_token.token)).to be_nil
    end

    it "returns the record for a token expiring later" do
      scim_token.update!(expires_at: 1.minute.from_now)

      expect(described_class.authenticate(scim_token.token)).to eq(scim_token)
    end

    it "returns nil for a discarded token" do
      scim_token.discard!

      expect(described_class.authenticate(scim_token.token)).to be_nil
    end

    [
      "lago_scim_abc",
      "Bearer foo",
      "",
      nil
    ].each do |token|
      it "returns nil without any query for #{token.inspect}" do
        result, queries = count_queries { described_class.authenticate(token) }

        expect(result).to be_nil
        expect(queries).to eq(0)
      end
    end

    it "returns nil without any query for a secret one character short" do
      token = scim_token.token.chop

      result, queries = count_queries { described_class.authenticate(token) }

      expect(result).to be_nil
      expect(queries).to eq(0)
    end

    it "looks up a well-formed token with a query" do
      token = scim_token.token

      _result, queries = count_queries { described_class.authenticate(token) }

      expect(queries).to eq(1)
    end
  end

  describe "#expired?" do
    subject(:scim_token) { build(:scim_token, expires_at:) }

    before { freeze_time }

    context "without an expiry" do
      let(:expires_at) { nil }

      it { is_expected.not_to be_expired }
    end

    context "with a past expiry" do
      let(:expires_at) { 1.second.ago }

      it { is_expected.to be_expired }
    end

    context "with an expiry equal to now" do
      let(:expires_at) { Time.current }

      it { is_expected.to be_expired }
    end

    context "with a future expiry" do
      let(:expires_at) { 1.second.from_now }

      it { is_expected.not_to be_expired }
    end

    it "checks against the given time" do
      expect(build(:scim_token, expires_at: 1.hour.from_now).expired?(2.hours.from_now)).to be(true)
    end
  end

  describe "factory" do
    it "builds an expired token with the :expired trait" do
      expect(build(:scim_token, :expired)).to be_expired
    end
  end
end
