# frozen_string_literal: true

require "rails_helper"

RSpec.describe ScimTokens::TrackUsageService do
  subject(:result) { described_class.call(scim_token:, now:) }

  let(:now) { Time.zone.parse("2026-12-10 12:00:00") }
  let(:scim_token) { create(:scim_token, last_used_at:) }
  let(:other_token) { create(:scim_token, organization: scim_token.organization, last_used_at: nil) }

  before { other_token }

  context "when the token was never used" do
    let(:last_used_at) { nil }

    it "sets last_used_at" do
      expect(result).to be_success
      expect(scim_token.reload.last_used_at).to eq(now)
      expect(other_token.reload.last_used_at).to be_nil
    end
  end

  context "when the token was used less than a minute ago" do
    let(:last_used_at) { now - 59.seconds }

    it "does not write" do
      expect(result).to be_success
      expect(scim_token.reload.last_used_at).to eq(now - 59.seconds)
    end
  end

  context "when the token was used a minute ago or more" do
    let(:last_used_at) { now - 1.minute }

    it "sets last_used_at" do
      expect(result).to be_success
      expect(scim_token.reload.last_used_at).to eq(now)
    end
  end

  context "without a given time" do
    subject(:result) { described_class.call(scim_token:) }

    let(:last_used_at) { nil }

    it "uses the current time" do
      freeze_time do
        expect(result).to be_success
        expect(scim_token.reload.last_used_at).to eq(Time.current)
      end
    end
  end
end
