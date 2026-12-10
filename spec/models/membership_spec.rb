# frozen_string_literal: true

require "rails_helper"

RSpec.describe Membership do
  subject(:membership) { create(:membership) }

  let_it_be(:organization) { create_default(:organization) }

  it { is_expected.to belong_to(:organization) }
  it { is_expected.to belong_to(:user) }
  it { is_expected.to have_many(:ai_conversations) }
  it { is_expected.to have_many(:data_exports) }
  it { is_expected.to have_many(:membership_roles) }
  it { is_expected.to have_many(:roles).through(:membership_roles) }

  it_behaves_like "paper_trail traceable"

  describe ".admins" do
    let(:organization) { create(:organization) }
    let(:admin_membership) { create(:membership, organization:) }
    let(:finance_membership) { create(:membership, organization:) }

    before do
      create(:membership_role, membership: admin_membership, role: create(:role, :admin))
      create(:membership_role, membership: finance_membership, role: create(:role, :finance))
    end

    it "returns only memberships with admin roles" do
      expect(described_class.admins).to eq([admin_membership])
    end
  end

  describe "validations" do
    describe "user_id uniqueness validation" do
      subject(:new_membership) { build(:membership, organization:, user:) }

      let(:user) { create(:user) }

      context "when the user has an active membership in the organization" do
        before { create(:membership, organization:, user:) }

        it "is invalid" do
          expect(new_membership).not_to be_valid
          expect(new_membership.errors.details[:user_id].pluck(:error)).to eq([:taken])
        end
      end

      context "when the user only has a revoked membership in the organization" do
        before { create(:membership, :revoked, organization:, user:) }

        it { is_expected.to be_valid }
      end

      context "when the user has an active membership in another organization" do
        before { create(:membership, organization: create(:organization), user:) }

        it { is_expected.to be_valid }
      end
    end
  end

  describe "#admin?" do
    it "returns true when membership has admin role" do
      create(:membership_role, membership:, role: create(:role, :admin))
      expect(membership.admin?).to be true
    end

    it "returns false when membership has no admin role" do
      create(:membership_role, membership:, role: create(:role, :finance))
      expect(membership.admin?).to be false
    end

    it "returns false when membership has no roles" do
      expect(membership.admin?).to be false
    end
  end

  describe "#mark_as_revoked" do
    it "revokes the membership with a Time" do
      freeze_time do
        expect { membership.mark_as_revoked! }
          .to change { membership.reload.status }.from("active").to("revoked")
          .and change(membership, :revoked_at).from(nil).to(Time.current)
      end
    end
  end

  describe "#permissions_hash" do
    subject(:permissions_hash) { membership.permissions_hash }

    context "with admin role" do
      let(:membership) { create(:membership, roles: %i[admin]) }

      it "includes all existing permissions" do
        expect(permissions_hash.keys).to match_array(Permission.permissions_hash.keys)
      end

      it "returns all permissions as true" do
        expect(permissions_hash.values).to all(be true)
      end
    end

    context "with admin role on a sandbox organization" do
      let(:sandbox) { create(:organization, :sandbox, production_organization: organization) }
      let(:membership) { create(:membership, organization: sandbox, roles: %i[admin]) }

      it "does not hold the permissions its production manages" do
        expect(permissions_hash).to include("authentication_methods:update" => false)
      end

      it "holds every other permission, its own members and roles included" do
        expect(permissions_hash.except(*described_class::SANDBOX_DENIED_PERMISSIONS).values).to all(be true)
        expect(permissions_hash).to include(
          "customers:view" => true,
          "organization:integrations:create" => true,
          "organization:members:create" => true,
          "organization:members:update" => true,
          "organization:members:delete" => true,
          "roles:create" => true,
          "roles:update" => true,
          "roles:delete" => true
        )
      end

      it "only denies permissions that exist" do
        expect(Permission.permissions_hash.keys).to include(*described_class::SANDBOX_DENIED_PERMISSIONS)
      end
    end

    context "with finance role" do
      let(:membership) { create(:membership, roles: %i[finance]) }

      it "includes all existing permissions" do
        expect(permissions_hash.keys).to match_array(Permission.permissions_hash.keys)
      end

      it "returns true for finance-specific permissions" do
        expect(permissions_hash).to include("analytics:view" => true)
      end

      it "returns false for non-finance permissions" do
        expect(permissions_hash).to include("coupons:attach" => false)
      end

      it "can update customers, and so generate customer portal URLs, but not create or delete them" do
        expect(permissions_hash).to include(
          "customers:update" => true,
          "customers:create" => false,
          "customers:delete" => false
        )
      end
    end

    context "with manager role" do
      let(:membership) { create(:membership, roles: %i[manager]) }

      it "includes all existing permissions" do
        expect(permissions_hash.keys).to match_array(Permission.permissions_hash.keys)
      end

      it "returns true for manager-specific permissions" do
        expect(permissions_hash).to include("coupons:attach" => true)
      end

      it "returns false for non-manager permissions" do
        expect(permissions_hash).to include("pricing_units:view" => false)
      end
    end

    context "with custom role" do
      let_it_be(:organization) { create_default(:organization) }
      let(:role) { create(:role, :custom, organization:, permissions: %w[foo addons:view]) }
      let(:membership) { create(:membership, organization:, role:) }

      it "includes all existing permissions" do
        expect(permissions_hash.keys).to match_array(Permission.permissions_hash.keys)
      end

      it "excludes non-existing permissions" do
        expect(permissions_hash).not_to be_key("foo")
      end

      it "returns true for custom permissions" do
        expect(permissions_hash).to include("addons:view" => true)
      end

      it "returns false for other permissions" do
        expect(permissions_hash.except("addons:view").values).to all(be false)
      end
    end

    context "with mixed roles" do
      let_it_be(:organization) { create_default(:organization) }
      let(:role) { create(:role, :custom, organization:, permissions: %w[foo addons:view]) }
      let(:membership) { create(:membership, organization:, role:, roles: %i[finance]) }

      it "includes all existing permissions" do
        expect(permissions_hash.keys).to match_array(Permission.permissions_hash.keys)
      end

      it "excludes non-existing permissions" do
        expect(permissions_hash).not_to be_key("foo")
      end

      it "returns true for custom permissions" do
        expect(permissions_hash).to include("addons:view" => true)
      end

      it "returns true for predefined permissions" do
        expect(permissions_hash).to include("analytics:view" => true)
      end

      it "returns false for disabled permissions" do
        expect(permissions_hash).to include("coupons:attach" => false)
      end
    end
  end

  describe "#can_grant_permissions?" do
    subject(:can_grant) { membership.can_grant_permissions?(permissions) }

    let(:membership) { create(:membership, roles: %i[finance]) }

    context "when the member holds every permission" do
      let(:permissions) { %w[organization:view] }

      it { is_expected.to be(true) }
    end

    context "when a permission is not held" do
      let(:permissions) { %w[organization:view developers:keys:manage] }

      it { is_expected.to be(false) }
    end

    context "when the member is admin" do
      let(:membership) { create(:membership, roles: %i[admin]) }
      let(:permissions) { %w[developers:keys:manage] }

      it { is_expected.to be(true) }
    end
  end

  describe "#can_grant_roles?" do
    subject(:can_grant) { membership.can_grant_roles?(roles) }

    let(:organization) { create(:organization) }
    let(:membership) { create(:membership, organization:, roles: %i[finance]) }
    let(:weak_role) { create(:role, :custom, organization:, permissions: %w[organization:view]) }
    let(:strong_role) { create(:role, :custom, organization:, permissions: %w[organization:view developers:keys:manage]) }

    context "when the member is admin" do
      let(:membership) { create(:membership, organization:, roles: %i[admin]) }
      let(:roles) { [strong_role] }

      it { is_expected.to be(true) }
    end

    context "when the member holds every permission of the roles" do
      let(:roles) { [create(:role, :finance), weak_role] }

      it { is_expected.to be(true) }
    end

    context "when a role has a permission the member does not hold" do
      let(:roles) { [weak_role, strong_role] }

      it { is_expected.to be(false) }
    end

    context "when a non-admin member holding every permission grants the admin role" do
      let(:membership) { create(:membership, organization:, role: all_permissions_role) }
      let(:all_permissions_role) { create(:role, :custom, organization:, permissions: Permission.permissions_hash.keys) }
      let(:roles) { [create(:role, :admin)] }

      it { is_expected.to be(false) }
    end

    context "with no roles" do
      let(:roles) { [] }

      it { is_expected.to be(true) }
    end
  end
end
