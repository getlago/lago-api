# frozen_string_literal: true

require "rails_helper"

RSpec.describe Organizations::LinkSandboxService do
  subject(:result) { described_class.call(production_organization: production, sandbox_organization: target, actor:) }

  include_context "with self-serve enabled"
  include_context "with mocked security logger"

  let(:actor) { create(:user) }
  let(:production) { create(:organization, premium_integrations: %w[okta]) }
  let(:target) { create(:organization) }
  let(:member) { create(:user) }

  before { create(:membership, user: member, organization: production, roles: %i[admin]) }

  it "links the target as the sandbox and mirrors settings and members" do
    expect(result).to be_success
    expect(target.reload).to have_attributes(environment: "sandbox", production_organization_id: production.id,
      premium_integrations: %w[okta])
    expect(production.reload.sandbox_organization).to eq(target)
    expect(target.memberships.active.sole).to have_attributes(user: member, roles: [Role.find_by(code: "admin")])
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

  it "keeps the target's members that production also has, with the same roles" do
    create(:membership, user: member, organization: target, roles: %i[admin])

    expect(result).to be_success
    expect(target.memberships.active.sole.roles.map(&:code)).to eq(%w[admin])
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

    context "when production has the top-priority wallet stamping flag" do
      let(:production) { create(:organization, premium_integrations: %w[okta], clickhouse_events_store: true, feature_flags: %w[top_prio_wallet_stamping]) }

      it "refuses a target that is not on the ClickHouse events store" do
        expect(refusal).to eq("sandbox_events_store_mismatch")
        expect(target.reload).to be_production
      end

      it "links a target on the ClickHouse events store" do
        target.update!(clickhouse_events_store: true, feature_flags: %w[top_prio_wallet_stamping])

        expect(result).to be_success
      end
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

    it "refuses a target whose free login methods are stricter" do
      target.update!(authentication_methods: %w[google_oauth])

      expect(refusal).to eq("sandbox_has_stricter_authentication")
    end

    it "refuses a target with pending invites" do
      create(:invite, organization: target)

      expect(refusal).to eq("sandbox_has_pending_invites")
    end

    it "refuses a target with members production lacks" do
      create(:membership, organization: target)

      expect(refusal).to eq("sandbox_has_other_members")
    end

    it "refuses a target whose member holds other roles than on production" do
      create(:membership, user: member, organization: target, roles: %i[finance])

      expect(refusal).to eq("sandbox_has_other_member_roles")
      expect(target.memberships.active.sole.roles.map(&:code)).to eq(%w[finance])
    end

    it "refuses a target whose member holds a role more than on production" do
      create(:membership, user: member, organization: target, roles: %i[admin finance])

      expect(refusal).to eq("sandbox_has_other_member_roles")
    end

    it "refuses a target with a custom role production lacks" do
      create(:role, organization: target, code: "ops")

      expect(refusal).to eq("sandbox_has_other_roles")
    end

    it "refuses a target with a custom role production defines differently" do
      create(:role, organization: production, code: "ops", name: "Ops", permissions: %w[organization:view customers:view])
      create(:role, organization: target, code: "ops", name: "Ops", permissions: %w[organization:view])

      expect(refusal).to eq("sandbox_has_other_roles")
      expect(target.roles.sole.permissions).to eq(%w[organization:view])
    end

    it "refuses a target with a custom role production names differently" do
      create(:role, organization: production, code: "ops", name: "Ops", permissions: %w[organization:view])
      create(:role, organization: target, code: "ops", name: "Operations", permissions: %w[organization:view])

      expect(refusal).to eq("sandbox_has_other_roles")
    end

    it "refuses a target with a custom role production describes differently" do
      create(:role, organization: production, code: "ops", name: "Ops", description: "Runs ops", permissions: %w[organization:view])
      create(:role, organization: target, code: "ops", name: "Ops", description: "On call", permissions: %w[organization:view])

      expect(refusal).to eq("sandbox_has_other_roles")
      expect(target.roles.sole.description).to eq("On call")
    end

    it "writes nothing when it refuses" do
      create(:membership, organization: target)

      expect { result }.not_to change { target.reload.attributes }
    end
  end

  context "when the target has the custom roles of production" do
    before do
      create(:role, organization: production, code: "ops", name: "Ops", permissions: %w[organization:view customers:view])
      create(:role, organization: target, code: "ops", name: "Ops", permissions: %w[customers:view organization:view])
      create(:role, organization: create(:organization), code: "other", name: "Other")
      create(:role, organization: target, code: "old", name: "Old").discard!
    end

    it "links it" do
      expect(result).to be_success
      expect(target.reload).to be_sandbox
    end

    it "copies the custom roles of production that no member holds" do
      create(:role, organization: production, code: "unused", name: "Unused", permissions: %w[customers:view])

      expect(result).to be_success
      expect(target.roles.map { [it.code, it.name, it.permissions.sort] }).to match_array([
        ["ops", "Ops", %w[customers:view organization:view]],
        ["unused", "Unused", %w[customers:view]]
      ])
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
      allow(Memberships::SyncSandboxService).to receive(:call!)
        .and_raise(BaseResult.new.forbidden_failure!(code: "sandbox_managed_by_production").error)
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
      allow(Memberships::SyncSandboxService).to receive(:call!) do
        syncing << true
        release.pop
      end

      link = Thread.new do
        ApplicationRecord.connection_pool.with_connection do
          described_class.call(production_organization: production, sandbox_organization: target, actor:)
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
      allow(Memberships::SyncSandboxService).to receive(:call!) do
        syncing << true
        release.pop
      end

      link = Thread.new do
        ApplicationRecord.connection_pool.with_connection do
          described_class.call(production_organization: production, sandbox_organization: target, actor:)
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
        allow(Memberships::SyncSandboxService).to receive(:call!) do
          syncing << true
          release.pop
        end

        link = Thread.new do
          ApplicationRecord.connection_pool.with_connection do
            described_class.call(production_organization: production, sandbox_organization: target, actor:)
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
