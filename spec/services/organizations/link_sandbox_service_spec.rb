# frozen_string_literal: true

require "rails_helper"

RSpec.describe Organizations::LinkSandboxService do
  subject(:result) { described_class.call(production_organization: production, sandbox_organization: target) }

  include_context "with self-serve enabled"
  include_context "with mocked security logger"

  let(:production) { create(:organization, premium_integrations: %w[okta]) }
  let(:target) { create(:organization) }
  let(:member) { create(:user) }

  before { create(:membership, user: member, organization: production, roles: %i[admin]) }

  it "links the target as the sandbox and mirrors settings, not members" do
    expect(result).to be_success
    expect(target.reload).to have_attributes(environment: "sandbox", production_organization_id: production.id,
      premium_integrations: %w[okta])
    expect(production.reload.sandbox_organization).to eq(target)
    expect(target.memberships).to be_empty
  end

  it "returns the sandbox with the settings it mirrored" do
    expect(result.sandbox_organization).to have_attributes(environment: "sandbox", premium_integrations: %w[okta])
  end

  it "turns off e-invoicing on the target's billing entities" do
    einvoicing_entity = create(:billing_entity, organization: target, country: "FR", einvoicing: true)
    other_entity = create(:billing_entity, organization: target)
    production_entity = create(:billing_entity, organization: production, country: "FR", einvoicing: true)

    expect(result).to be_success
    expect(einvoicing_entity.reload.einvoicing).to be(false)
    expect(other_entity.reload.einvoicing).to be(false)
    expect(production_entity.reload.einvoicing).to be(true)
  end

  it "keeps the target's own members, roles and invites" do
    create(:role, organization: production, code: "ops", name: "Ops", permissions: %w[customers:view])
    own_role = create(:role, organization: target, code: "ops", name: "Operations", permissions: %w[organization:view])
    own_member = create(:membership, organization: target, roles: %i[finance])
    create(:membership, user: member, organization: target, roles: %i[finance])
    invite = create(:invite, organization: target)

    expect(result).to be_success
    expect(target.roles.sole).to have_attributes(id: own_role.id, name: "Operations", permissions: %w[organization:view])
    expect(target.memberships.active.map { [it.user_id, it.roles.map(&:code)] })
      .to match_array([[own_member.user_id, %w[finance]], [member.id, %w[finance]]])
    expect(invite.reload).to be_pending
  end

  context "when self-serve is off" do
    let(:self_serve_env) { {"LAGO_SELF_SERVE_ENABLED" => "false"} }

    it "refuses it" do
      expect(result.error.code).to eq("self_serve_disabled")
    end
  end

  context "with unknown organizations" do
    it "answers not found" do
      expect(described_class.call(production_organization: nil, sandbox_organization: target).error.resource)
        .to eq("production_organization")
      expect(described_class.call(production_organization: production, sandbox_organization: nil).error.resource)
        .to eq("sandbox_organization")
    end
  end

  context "with the same organization twice" do
    let(:target) { production }

    it "refuses it" do
      expect(result.error.messages).to eq(sandbox_organization_id: ["cannot_link_organization_to_itself"])
    end
  end

  describe "refusals" do
    def refusal
      result.error&.code
    end

    it "refuses a production pending deletion" do
      production.update!(deletion_requested_at: Time.current)

      expect(refusal).to eq("organization_pending_deletion")
      expect(target.reload).to be_production
    end

    it "refuses a target pending deletion" do
      target.update!(deletion_requested_at: Time.current)

      expect(refusal).to eq("organization_pending_deletion")
      expect(target.reload).to be_production
    end

    it "refuses a deletion requested while it waited for the row locks" do
      allow(production).to receive(:lock!).and_wrap_original do |original, *args|
        Organization.where(id: production.id).update_all(deletion_requested_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
        original.call(*args)
      end

      expect(refusal).to eq("organization_pending_deletion")
      expect(target.reload).to be_production
    end

    it "refuses a production that is a sandbox" do
      production.update!(environment: "sandbox", production_organization: create(:organization))

      expect(refusal).to eq("production_is_a_sandbox")
    end

    it "refuses a production that already has a sandbox" do
      create(:organization, :sandbox, production_organization: production)

      expect(refusal).to eq("production_already_has_sandbox")
    end

    it "refuses a target that is already a sandbox, of this production included" do
      target.update!(environment: "sandbox", production_organization: production)

      expect(refusal).to eq("sandbox_already_linked")
    end

    it "refuses a target that has a sandbox" do
      create(:organization, :sandbox, production_organization: target)

      expect(refusal).to eq("sandbox_has_sandbox")
    end

    it "refuses a self-serve target" do
      target.update!(self_serve: true)

      expect(refusal).to eq("sandbox_is_self_serve")
    end

    it "refuses a deactivated target" do
      target.update!(activation_status: "deactivated", deactivation_reason: "fraud", deactivated_at: Time.current)

      expect(refusal).to eq("sandbox_is_deactivated")
      expect(target.reload).to be_production
    end

    it "refuses a target with a live payment provider" do
      create(:stripe_provider, organization: target, secret_key: "sk_live_123")

      expect(refusal).to eq("sandbox_has_live_payment_provider")
      expect(target.reload).to be_production
    end

    it "refuses a target with a payment provider whose test credentials cannot be told from live ones" do
      create(:moneyhash_provider, organization: target)

      expect(refusal).to eq("sandbox_has_live_payment_provider")
    end

    context "when Lago runs in production" do
      before { allow(Rails.env).to receive(:production?).and_return(true) }

      it "refuses a target whose Cashfree provider calls the live host" do
        create(:cashfree_provider, organization: target)

        expect(refusal).to eq("sandbox_has_live_payment_provider")
      end
    end

    it "links a target whose payment providers are in test mode or deleted" do
      create(:stripe_provider, organization: target, secret_key: "sk_test_123")
      create(:stripe_provider, organization: target, secret_key: "sk_live_123", deleted_at: Time.current)

      expect(result).to be_success
    end

    it "refuses a target with a production Fonoa integration" do
      create(:fonoa_integration, organization: target, settings: {environment: "production", lookup_enabled: false})

      expect(refusal).to eq("sandbox_has_production_fonoa_integration")
      expect(target.reload).to be_production
    end

    it "links a target whose Fonoa integration uses the test environment" do
      create(:fonoa_integration, organization: target)

      expect(result).to be_success
    end

    it "refuses a target with its own SSO integration" do
      create(:okta_integration, organization: target)

      expect(refusal).to eq("sandbox_has_sso_integration")
    end

    it "refuses a target with premium integrations production lacks" do
      target.update!(premium_integrations: %w[api_permissions])

      expect(refusal).to eq("sandbox_has_extra_premium_integrations")
    end

    it "refuses a target with feature flags production lacks" do
      target.update!(feature_flags: [FeatureFlag::DEFINITION.keys.first])

      expect(refusal).to eq("sandbox_has_extra_feature_flags")
    end

    context "when production runs x402 on mainnet" do
      let(:production) { create(:organization, premium_integrations: %w[okta], feature_flags: %w[x402_mainnet]) }

      it "refuses a target with a mainnet x402 connection" do
        target.update!(feature_flags: %w[x402_mainnet])
        create(:x402_connection, :mainnet, organization: target)

        expect(refusal).to eq("sandbox_has_mainnet_x402_connection")
      end

      it "links a target whose kept x402 connections run on testnet, and keeps them enabled" do
        connection = create(:x402_connection, organization: target)
        create(:x402_connection, :mainnet, :discarded, :saved_before_switch, organization: target)

        expect(result).to be_success
        expect(target.reload.feature_flags).to eq(%w[x402_mainnet])
        expect(connection.reload.environment_enabled?).to be(true)
      end
    end

    it "links a target with other login methods and keeps them" do
      target.update!(authentication_methods: %w[google_oauth])

      expect(result).to be_success
      expect(target.reload.authentication_methods).to eq(%w[google_oauth])
    end

    it "writes nothing when it refuses" do
      create(:organization, :sandbox, production_organization: target)

      expect { result }.not_to change { target.reload.attributes }
    end
  end

  context "when another sandbox of production is created during the link" do
    before do
      allow(target).to receive(:update!).and_wrap_original do |original, *args, **kwargs|
        create(:organization, :sandbox, production_organization: production)
        original.call(*args, **kwargs)
      end
    end

    it "answers as the uniqueness validation would" do
      expect(result.error.messages).to eq(production_organization_id: ["value_already_exist"])
      expect(target.reload).to have_attributes(environment: "production", production_organization_id: nil)
    end
  end

  context "when another link holds the lock" do
    before do
      allow(Organization).to receive(:with_advisory_lock!)
        .and_raise(WithAdvisoryLock::FailedToAcquireLock.new(described_class::LOCK_KEY))
    end

    it "fails with lock_acquisition_failed" do
      expect(result.error).to be_a(BaseService::LockAcquisitionFailure)
      expect(result.error.code).to eq("lock_acquisition_failed")
      expect(target.reload).to be_production
    end
  end

  context "when a mirror fails" do
    before do
      allow(Organizations::SyncSandboxSettingsService).to receive(:call!)
        .and_raise(BaseResult.new.service_failure!(code: "error", message: "mirror failed").error)
    end

    it "rolls the link back" do
      einvoicing_entity = create(:billing_entity, organization: target, country: "FR", einvoicing: true)

      expect(result).to be_failure
      expect(target.reload).to have_attributes(environment: "production", production_organization_id: nil)
      expect(einvoicing_entity.reload.einvoicing).to be(true)
    end
  end

  context "when the link holds its locks", transaction: false do
    it "lets production keep writing its own records" do
      syncing = Queue.new
      release = Queue.new
      allow(Organizations::SyncSandboxSettingsService).to receive(:call!).and_wrap_original do |original, **kwargs|
        syncing << true
        release.pop
        original.call(**kwargs)
      end

      link = Thread.new do
        ApplicationRecord.connection_pool.with_connection do
          described_class.call(production_organization: production, sandbox_organization: target)
        end
      end

      begin
        Timeout.timeout(10) { syncing.pop }
        # A child insert takes FOR KEY SHARE on its organization, which FOR UPDATE would block.
        customer = ApplicationRecord.transaction do
          ApplicationRecord.connection.execute("SET LOCAL lock_timeout = '2s'")
          create(:customer, organization: production)
        end
      ensure
        release << true
      end

      expect(customer).to be_persisted
      expect(Timeout.timeout(10) { link.value }).to be_success
    end

    it "makes a payment provider connected meanwhile wait for it, then refuses a live key" do
      syncing = Queue.new
      release = Queue.new
      allow(Organizations::SyncSandboxSettingsService).to receive(:call!).and_wrap_original do |original, **kwargs|
        syncing << true
        release.pop
        original.call(**kwargs)
      end

      link = Thread.new do
        ApplicationRecord.connection_pool.with_connection do
          described_class.call(production_organization: production, sandbox_organization: target)
        end
      end

      begin
        Timeout.timeout(10) { syncing.pop }
        connect = Thread.new do
          ApplicationRecord.connection_pool.with_connection do
            PaymentProviders::StripeService.new.create_or_update(organization_id: target.id, secret_key: "sk_live_123", code: "stripe", name: "Stripe")
          end
        end
        # Released once the connection waits on the link's lock, or has gone through without waiting.
        Timeout.timeout(10) do
          sleep(0.05) while connect.alive? &&
              ApplicationRecord.connection.select_value("SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock' AND datname = current_database()").zero?
        end
      ensure
        release << true
      end

      expect(Timeout.timeout(10) { link.value }).to be_success
      expect(Timeout.timeout(10) { connect.value }.error.messages).to eq(secret_key: ["sandbox_requires_test_credentials"])
      expect(target.payment_providers).to be_empty
    end

    context "when a second link starts" do
      let(:other_production) { create(:organization) }
      let(:other_target) { create(:organization) }

      before do
        other_production
        other_target
        stub_const("#{described_class}::LOCK_TIMEOUT_SECONDS", 0.5)
      end

      it "waits for the first link's transaction, then gives up without linking" do
        syncing = Queue.new
        release = Queue.new
        allow(Organizations::SyncSandboxSettingsService).to receive(:call!).and_wrap_original do |original, **kwargs|
          syncing << true
          release.pop
          original.call(**kwargs)
        end

        link = Thread.new do
          ApplicationRecord.connection_pool.with_connection do
            described_class.call(production_organization: production, sandbox_organization: target)
          end
        end

        begin
          Timeout.timeout(10) { syncing.pop }
          second = described_class.call(production_organization: other_production, sandbox_organization: other_target)
        ensure
          release << true
        end

        expect(second.error.code).to eq("lock_acquisition_failed")
        expect(other_target.reload).to be_production
        expect(Timeout.timeout(10) { link.value }).to be_success
      end
    end
  end
end
