# frozen_string_literal: true

require "rails_helper"

RSpec.describe Memberships::UpdateService do
  subject(:result) { described_class.call(user: acting_user, membership:, params:) }

  include_context "with mocked security logger"

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership, refind: true) { create(:membership) }
  let_it_be(:acting_user) { create(:membership, organization:).user }
  let(:admin_role) { create(:role, :admin) }
  let!(:manager_role) { create(:role, :manager) }
  let(:params) { {roles: %w[manager]} }

  describe "#call" do
    context "when another admin exists" do
      let(:other_membership) { create(:membership, organization:) }
      let(:acting_user) { other_membership.user }

      before do
        create(:membership_role, membership:, role: admin_role)
        create(:membership_role, membership: other_membership, role: admin_role)
      end

      it "updates the role" do
        expect(result).to be_success
        expect(result.membership.roles).to eq([manager_role])
      end

      it "expires the keys the AI agent holds with the previous permissions" do
        api_key = ApiKeys::CreateMemberKeyService.call!(membership:).api_key

        result

        expect(ApiKey.unscoped.find(api_key.id)).to be_expired
      end

      it_behaves_like "produces a security log", "user.role_edited" do
        before { result }
      end
    end

    context "when another request revoked the membership after it was loaded" do
      let(:other_membership) { create(:membership, organization:) }
      let(:acting_user) { other_membership.user }

      before do
        create(:membership_role, membership:, role: admin_role)
        create(:membership_role, membership: other_membership, role: admin_role)
        Membership.find(membership.id).mark_as_revoked!
      end

      it "answers that the membership is not found and grants no role" do
        expect(result.error.error_code).to eq("membership_not_found")
        expect(MembershipRole.where(membership:, role: manager_role)).to be_empty
      end

      it_behaves_like "does not produce a security log" do
        before { result }
      end
    end

    context "when the organization has a sandbox" do
      let(:production) { create(:organization, :with_sandbox) }
      let(:sandbox) { production.sandbox_organization }
      let(:membership) { create(:membership, organization: production, roles: %i[finance]) }
      let(:acting_user) { create(:membership, organization: production, roles: %i[admin]).user }

      before { create(:membership, user: membership.user, organization: sandbox, roles: %i[finance]) }

      it "keeps the roles of the sandbox membership" do
        expect(result).to be_success
        expect(sandbox.memberships.active.find_by(user: membership.user).roles.map(&:code)).to eq(%w[finance])
      end
    end

    context "when the membership belongs to a sandbox" do
      let(:sandbox) { create(:organization, :sandbox) }
      let(:membership) { create(:membership, organization: sandbox, roles: %i[finance]) }
      let(:acting_user) { create(:membership, organization: sandbox, roles: %i[admin]).user }

      it "updates its roles" do
        expect(result).to be_success
        expect(membership.reload.roles).to eq([manager_role])
      end
    end

    context "when admin grants admin role to another member" do
      let_it_be(:acting_membership) { create(:membership, organization:) }
      let(:acting_user) { acting_membership.user }
      let(:params) { {roles: %w[admin]} }

      before do
        create(:membership_role, membership: acting_membership, role: admin_role)
        create(:membership_role, membership:, role: manager_role)
      end

      it "updates the role" do
        expect(result).to be_success
        expect(result.membership.roles).to eq([admin_role])
      end

      it_behaves_like "produces a security log", "user.role_edited" do
        before { result }
      end
    end

    context "when non-admin grants admin role to another member" do
      let(:params) { {roles: %w[admin]} }

      before do
        admin_role
        create(:membership_role, membership:, role: manager_role)
      end

      it "returns an error" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("cannot_grant_admin")
      end

      it_behaves_like "does not produce a security log" do
        before { result }
      end
    end

    context "when non-admin grants a role with permissions they do not hold" do
      let(:acting_membership) { create(:membership, organization:, roles: %i[finance]) }
      let(:acting_user) { acting_membership.user }
      let(:custom_role) { create(:role, :custom, organization:, permissions: %w[developers:keys:manage]) }
      let(:params) { {roles: [custom_role.code]} }

      before { create(:membership_role, membership:, role: manager_role) }

      it "returns an error" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("cannot_grant_permissions")
        expect(membership.reload.roles).to eq([manager_role])
      end

      it_behaves_like "does not produce a security log" do
        before { result }
      end

      context "when the member assigns the role to themselves" do
        let(:organization) { create(:organization) }
        let(:membership) { acting_membership }

        it "returns an error" do
          expect(result.error.code).to eq("cannot_grant_permissions")
        end
      end
    end

    context "when non-admin keeps a role they do not hold and adds one they hold" do
      let(:acting_membership) { create(:membership, organization:, roles: %i[finance]) }
      let(:acting_user) { acting_membership.user }
      let(:custom_role) { create(:role, :custom, organization:, permissions: %w[developers:keys:manage]) }
      let(:finance_role) { Role.find_by!(code: "finance", organization_id: nil) }
      let(:params) { {roles: [custom_role.code, "finance"]} }

      before { create(:membership_role, membership:, role: custom_role) }

      it "updates the roles" do
        expect(result).to be_success
        expect(result.membership.roles).to match_array([custom_role, finance_role])
      end
    end

    context "when non-admin grants a role within their own permissions" do
      let(:acting_membership) { create(:membership, organization:, roles: %i[finance]) }
      let(:acting_user) { acting_membership.user }
      let(:custom_role) { create(:role, :custom, organization:, permissions: %w[organization:view]) }
      let(:params) { {roles: [custom_role.code]} }

      before { create(:membership_role, membership:, role: manager_role) }

      it "updates the role" do
        expect(result).to be_success
        expect(result.membership.roles).to eq([custom_role])
      end
    end

    context "when membership is the last admin" do
      before { create(:membership_role, membership:, role: admin_role) }

      it "returns an error" do
        expect(result).not_to be_success
        expect(result.error.code).to eq("last_admin")
      end

      it_behaves_like "does not produce a security log" do
        before { result }
      end
    end

    context "when membership is not found" do
      it "returns an error" do
        result = described_class.call(user: acting_user, membership: nil, params:)

        expect(result).not_to be_success
        expect(result.error.error_code).to eq("membership_not_found")
      end

      it_behaves_like "does not produce a security log" do
        before { described_class.call(user: acting_user, membership: nil, params:) }
      end
    end

    context "when role is invalid" do
      before { create(:membership_role, membership:, role: admin_role) }

      let(:params) { {roles: %w[invalid]} }

      it "returns an error" do
        expect(result).not_to be_success
        expect(result.error.error_code).to eq("role_not_found")
      end

      it_behaves_like "does not produce a security log" do
        before { result }
      end
    end
  end
end
