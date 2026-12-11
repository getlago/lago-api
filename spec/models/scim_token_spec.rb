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

    it "requires a token digest once created, as creation generates it" do
      expect(create(:scim_token)).to validate_presence_of(:token_digest)
    end
  end

  describe "#token" do
    let(:scim_token) { create(:scim_token) }

    it "stores only the SHA-256 digest of the secret" do
      secret = described_class::TOKEN_FORMAT.match(scim_token.token)[2]

      expect(scim_token.token_digest).to match(/\A\h{64}\z/)
      expect(scim_token.token_digest).to eq(OpenSSL::Digest::SHA256.hexdigest(secret))
      expect(scim_token.token_digest).not_to eq(scim_token.token)
      expect(scim_token.token_digest).not_to include(secret)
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

      expect(other.token_digest).not_to eq(scim_token.token_digest)
    end

    it "does not change the digest on update" do
      expect { scim_token.update!(name: "renamed") }.not_to change { scim_token.reload.token_digest }
    end
  end

  describe ".parse" do
    let(:id) { SecureRandom.uuid }
    let(:secret) { SecureRandom.urlsafe_base64(32) }

    it "returns the id and the secret of a well-formed token" do
      expect(described_class.parse("lago_scim_#{id}_#{secret}")).to eq([id, secret])
    end

    it "returns the id and the secret of a token created by the model" do
      scim_token = create(:scim_token)

      expect(described_class.parse(scim_token.token)&.first).to eq(scim_token.id)
    end

    it "accepts an uppercase id" do
      expect(described_class.parse("lago_scim_#{id.upcase}_#{secret}")).to eq([id.upcase, secret])
    end

    [
      nil,
      "",
      "lago_scim_abc",
      "Bearer foo",
      "lago_scim_00000000-0000-4000-8000-000000000000_#{"a" * 42}",
      "lago_scim_00000000-0000-4000-8000-000000000000_#{"a" * 44}",
      "lago_scim_00000000-0000-4000-8000-000000000000_#{"a" * 42}!",
      "xlago_scim_00000000-0000-4000-8000-000000000000_#{"a" * 43}"
    ].each do |token|
      it "returns nil for #{token.inspect}" do
        expect(described_class.parse(token)).to be_nil
      end
    end
  end

  describe "#authentic?" do
    let(:scim_token) { create(:scim_token) }
    let(:secret) { described_class.parse(scim_token.token).last }

    it "accepts the secret of the token" do
      expect(scim_token.authentic?(secret)).to be(true)
    end

    it "refuses a wrong secret" do
      expect(scim_token.authentic?(SecureRandom.urlsafe_base64(32))).to be(false)
    end

    it "refuses a nil secret" do
      expect(scim_token.authentic?(nil)).to be(false)
    end

    it "refuses the right secret of a token expiring now" do
      freeze_time do
        scim_token.update!(expires_at: Time.current)

        expect(scim_token.authentic?(secret)).to be(false)
      end
    end

    it "accepts the right secret of a token expiring later" do
      scim_token.update!(expires_at: 1.minute.from_now)

      expect(scim_token.authentic?(secret)).to be(true)
    end

    it "refuses the right secret of a revoked token" do
      scim_token.discard!

      expect(scim_token.authentic?(secret)).to be(false)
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
end
