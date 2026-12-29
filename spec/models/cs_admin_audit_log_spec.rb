# frozen_string_literal: true

require "rails_helper"

RSpec.describe CsAdminAuditLog, type: :model do
  subject(:audit_log) { build(:cs_admin_audit_log) }

  describe "enums" do
    it do
      expect(subject).to define_enum_for(:action)
        .with_values(toggle_on: 0, toggle_off: 1, org_created: 2, rollback: 3, sandbox_linked: 4, deletion_requested: 5,
          deletion_retried: 6, org_deactivated: 7, org_reactivated: 8)
        .validating

      expect(subject).to define_enum_for(:feature_type)
        .with_values(premium_integration: 0, feature_flag: 1, organization: 2)
        .validating
    end
  end

  describe "associations" do
    it do
      expect(subject).to belong_to(:actor_user).class_name("User")
      expect(subject).to belong_to(:organization)
      expect(subject).to belong_to(:rollback_of).class_name("CsAdminAuditLog").optional
      expect(subject).to have_one(:rollback)
        .class_name("CsAdminAuditLog")
        .with_foreign_key(:rollback_of_id)
        .inverse_of(:rollback_of)
    end
  end

  describe "#rolled_back?" do
    let(:audit_log) { create(:cs_admin_audit_log) }

    it "is false when no other log points at it" do
      expect(audit_log.rolled_back?).to be(false)
    end

    it "is true once a rollback log points at it" do
      create(:cs_admin_audit_log, action: :rollback, rollback_of: audit_log, organization: audit_log.organization)

      expect(audit_log.reload.rolled_back?).to be(true)
    end
  end

  describe "#rollbackable?" do
    let(:audit_log) { create(:cs_admin_audit_log) }

    it "is true for a toggle on a production organization" do
      expect(audit_log.rollbackable?).to be(true)
    end

    it "is false once rolled back" do
      create(:cs_admin_audit_log, action: :rollback, rollback_of: audit_log, organization: audit_log.organization)

      expect(audit_log.reload.rollbackable?).to be(false)
    end

    it "is false for a rollback" do
      expect(build(:cs_admin_audit_log, action: :rollback).rollbackable?).to be(false)
    end

    it "is false for an organization creation" do
      expect(build(:cs_admin_audit_log, action: :org_created, feature_type: :organization).rollbackable?).to be(false)
    end

    it "is false for a deactivation" do
      expect(build(:cs_admin_audit_log, action: :org_deactivated, feature_type: :organization).rollbackable?)
        .to be(false)
    end

    it "is false for an entry of a sandbox" do
      expect(build(:cs_admin_audit_log, organization: build(:organization, :sandbox)).rollbackable?).to be(false)
    end
  end

  describe "Scopes" do
    describe ".newest_first" do
      let(:org) { create(:organization) }
      let!(:log1) { create(:cs_admin_audit_log, organization: org, created_at: 1.day.ago) }
      let!(:log2) { create(:cs_admin_audit_log, organization: org, created_at: Time.current) }

      it "orders by newest first" do
        expect(described_class.newest_first.to_a).to eq([log2, log1])
      end
    end
  end

  describe "validations" do
    it do
      expect(subject).to validate_presence_of(:actor_email)
      expect(subject).to validate_presence_of(:action)
      expect(subject).to validate_presence_of(:feature_type)
      expect(subject).to validate_presence_of(:feature_key)
      expect(subject).to validate_presence_of(:reason)
      expect(subject).to validate_length_of(:reason).is_at_least(10).is_at_most(500)
    end
  end

  describe "rollback uniqueness" do
    it "rejects duplicate rollback records at the database level" do
      original = create(:cs_admin_audit_log)
      create(:cs_admin_audit_log, action: :rollback, rollback_of: original, organization: original.organization)

      expect do
        described_class.transaction(requires_new: true) do
          create(:cs_admin_audit_log, action: :rollback, rollback_of: original, organization: original.organization)
        end
      end.to raise_error(ActiveRecord::RecordNotUnique)
    end
  end
end
