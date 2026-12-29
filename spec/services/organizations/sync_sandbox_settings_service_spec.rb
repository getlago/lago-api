# frozen_string_literal: true

require "rails_helper"

RSpec.describe Organizations::SyncSandboxSettingsService do
  subject(:result) { described_class.call(organization: production) }

  let(:feature_flag) { FeatureFlag::DEFINITION.keys.first }
  let(:production) do
    create(:organization, premium_integrations: %w[okta security_logs], feature_flags: [feature_flag],
      authentication_methods: %w[email_password okta])
  end
  let(:sandbox) do
    create(:organization, :sandbox, production_organization: production, premium_integrations: %w[netsuite],
      authentication_methods: %w[email_password google_oauth])
  end

  before { sandbox }

  it "copies the settings and lists what changed" do
    expect(result.sandbox_organization.reload).to have_attributes(premium_integrations: %w[okta security_logs],
      feature_flags: [feature_flag])
    expect(result.changes).to eq(
      premium_integrations: {added: %w[okta security_logs], removed: %w[netsuite]},
      feature_flags: {added: [feature_flag], removed: []}
    )
  end

  it "keeps the sandbox's own login methods" do
    expect(result.sandbox_organization.reload.authentication_methods).to eq(%w[email_password google_oauth])
  end

  context "when production is served from the usage buckets" do
    let(:production) { create(:organization, :serving_realtime_usage, feature_flags: %w[realtime_usage]) }

    before { freeze_time }

    it "starts the sandbox's own ingestion, without serving it" do
      expect(result.sandbox_organization.reload).to have_attributes(
        realtime_usage_ingestion_started_at: Time.current,
        realtime_usage_serving_starts_at: nil
      )
    end
  end

  describe "SSO login methods of the sandbox" do
    let(:production) do
      create(:organization, premium_integrations: %w[okta], authentication_methods: %w[email_password okta])
    end
    let(:sandbox) do
      create(:organization, :sandbox, production_organization: production, authentication_methods: %w[google_oauth okta])
    end

    context "when production signs users in with Okta", :premium do
      before { create(:okta_integration, organization: production) }

      it "keeps it" do
        expect(result.sandbox_organization.reload.authentication_methods).to eq(%w[google_oauth okta])
      end

      context "when production just turned it on" do
        subject(:result) { described_class.call(organization: production, enabled_sso_methods: %w[okta entra_id]) }

        let(:sandbox) do
          create(:organization, :sandbox, production_organization: production, authentication_methods: %w[google_oauth])
        end

        it "adds the methods production serves, and only those" do
          expect(result.sandbox_organization.reload.authentication_methods).to eq(%w[google_oauth okta])
          expect(result.changes[:authentication_methods]).to eq(added: %w[okta], removed: [])
        end
      end
    end

    context "when production has no Okta integration", :premium do
      it "drops it" do
        expect(result.sandbox_organization.reload.authentication_methods).to eq(%w[google_oauth])
        expect(result.changes[:authentication_methods]).to eq(added: [], removed: %w[okta])
      end

      context "when it was the sandbox's only login method" do
        let(:sandbox) do
          create(:organization, :sandbox, production_organization: production, authentication_methods: %w[okta])
        end

        it "gives the sandbox the login methods production serves" do
          expect(result.sandbox_organization.reload.authentication_methods).to eq(%w[email_password])
        end
      end
    end
  end

  it "expires the sandbox API key cache" do
    allow(ApiKeys::CacheService).to receive(:expire_all_cache)

    result

    expect(ApiKeys::CacheService).to have_received(:expire_all_cache).with(sandbox)
  end

  it "reads production again under the lock, so a stale copy cannot undo a change" do
    stale = Organization.find(production.id)
    production.update!(premium_integrations: %w[okta])

    described_class.call!(organization: stale)

    expect(sandbox.reload.premium_integrations).to eq(%w[okta])
  end

  it "skips feature flags that are not defined anymore" do
    production.update_columns(feature_flags: [feature_flag, "removed_flag"]) # rubocop:disable Rails/SkipsModelValidations

    expect(result.sandbox_organization.reload.feature_flags).to eq([feature_flag])
  end

  context "when the sandbox is already in sync" do
    before { described_class.call!(organization: production) }

    it "changes nothing" do
      expect { result }.not_to change { sandbox.reload.updated_at }
      expect(result.changes).to eq({})
    end
  end

  context "when the caller's copy predates a link that made the organization a sandbox" do
    subject(:result) { described_class.call(organization: stale) }

    let(:linked) { create(:organization, premium_integrations: %w[netsuite]) }
    let(:stale) { Organization.find(linked.id) }

    before do
      stale
      linked.update!(environment: "sandbox", production_organization: create(:organization))
    end

    it "does nothing" do
      expect(result).to be_success
      expect(result.sandbox_organization).to be_nil
      expect(result.changes).to eq({})
      expect(linked.reload.premium_integrations).to eq(%w[netsuite])
    end
  end

  context "without a sandbox" do
    let(:sandbox) { nil }

    it "does nothing" do
      expect(result.sandbox_organization).to be_nil
      expect(result.changes).to eq({})
    end
  end
end
