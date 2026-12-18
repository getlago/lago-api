# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261217122606_add_realtime_usage_dates_to_organizations")

RSpec.describe AddRealtimeUsageDatesToOrganizations do
  subject(:migration) { described_class.new }

  let(:ingesting_organization) { create(:organization, feature_flags: %w[realtime_usage product_catalog]) }
  let(:other_organization) { create(:organization, feature_flags: %w[realtime_usage_alerts]) }
  let(:migrated_organization) { create(:organization, :serving_realtime_usage, feature_flags: %w[realtime_usage]) }

  before do
    freeze_time
    ingesting_organization.update!(realtime_usage_ingestion_started_at: nil)
    other_organization
    migrated_organization
  end

  describe "#backfill_dates" do
    it "dates the organizations already ingesting, and only those, from the migration" do
      migration.backfill_dates

      expect(ingesting_organization.reload).to have_attributes(
        realtime_usage_ingestion_started_at: Time.current,
        realtime_usage_serving_starts_at: Time.current
      )
      expect(other_organization.reload).to have_attributes(
        realtime_usage_ingestion_started_at: nil,
        realtime_usage_serving_starts_at: nil
      )
    end

    it "keeps the dates already set when it runs again" do
      migration.backfill_dates

      expect(migrated_organization.reload).to have_attributes(
        realtime_usage_ingestion_started_at: Time.utc(2000),
        realtime_usage_serving_starts_at: Time.utc(2000)
      )
    end
  end
end
