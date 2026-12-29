# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261201145956_discard_removals_of_deleted_features")

RSpec.describe DiscardRemovalsOfDeletedFeatures do
  subject(:migrate) { ActiveRecord::Migration.suppress_messages { described_class.new.up } }

  let(:organization) { create(:organization) }
  let(:deleted_feature) { create(:feature, organization:) }
  let(:live_feature) { create(:feature, organization:) }
  let(:deleted_privilege) { create(:privilege, organization:, feature: live_feature) }
  let(:live_privilege) { create(:privilege, organization:, feature: live_feature) }

  let(:subscription_removal) { create(:subscription_feature_removal, feature: deleted_feature) }
  let(:contract_removal) { create(:subscription_feature_removal, :contract, feature: deleted_feature) }
  let(:deleted_privilege_removal) { create(:subscription_feature_removal, privilege: deleted_privilege) }
  let(:live_feature_removal) { create(:subscription_feature_removal, feature: live_feature) }
  let(:live_privilege_removal) { create(:subscription_feature_removal, privilege: live_privilege) }
  let(:discarded_removal) { create(:subscription_feature_removal, feature: deleted_feature) }

  let(:created_at) { 2.days.ago.change(usec: 0) }
  let(:discarded_at) { 1.day.ago.change(usec: 0) }

  before do
    freeze_time

    travel_to(created_at) do
      subscription_removal
      contract_removal
      deleted_privilege_removal
      live_feature_removal
      live_privilege_removal
      discarded_removal
    end

    discarded_removal.update_columns(deleted_at: discarded_at, updated_at: discarded_at) # rubocop:disable Rails/SkipsModelValidations
    deleted_feature.update_column(:deleted_at, discarded_at) # rubocop:disable Rails/SkipsModelValidations
    deleted_privilege.update_column(:deleted_at, discarded_at) # rubocop:disable Rails/SkipsModelValidations
  end

  def reload_removal(removal)
    Entitlement::SubscriptionFeatureRemoval.with_discarded.find(removal.id)
  end

  it "discards the subscription and contract removals of a deleted feature" do
    migrate

    [subscription_removal, contract_removal].each do |removal|
      reloaded = reload_removal(removal)
      expect(reloaded.deleted_at).to eq(Time.current)
      expect(reloaded.updated_at).to eq(Time.current)
    end
  end

  it "discards the removals of a deleted privilege of a live feature" do
    migrate

    reloaded = reload_removal(deleted_privilege_removal)
    expect(reloaded.deleted_at).to eq(Time.current)
    expect(reloaded.updated_at).to eq(Time.current)
  end

  it "keeps the removals of a live feature and of a live privilege" do
    migrate

    [live_feature_removal, live_privilege_removal].each do |removal|
      reloaded = reload_removal(removal)
      expect(reloaded.deleted_at).to be_nil
      expect(reloaded.updated_at).to eq(created_at)
    end
  end

  it "keeps the timestamps of an already discarded removal" do
    migrate

    reloaded = reload_removal(discarded_removal)
    expect(reloaded.deleted_at).to eq(discarded_at)
    expect(reloaded.updated_at).to eq(discarded_at)
  end

  it "changes nothing more when run twice" do
    migrate
    first_run_at = Time.current

    travel_to(1.hour.from_now) { migrate }

    expect(reload_removal(subscription_removal).updated_at).to eq(first_run_at)
    expect(reload_removal(deleted_privilege_removal).updated_at).to eq(first_run_at)
    expect(reload_removal(live_feature_removal).deleted_at).to be_nil
    expect(reload_removal(discarded_removal).updated_at).to eq(discarded_at)
  end
end
