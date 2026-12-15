# frozen_string_literal: true

require "rails_helper"

RSpec.describe Roles::DestroyService do
  include_context "with mocked security logger"

  describe "#call" do
    subject(:result) { described_class.call(role:) }

    let_it_be(:organization) { create(:organization) }
    let(:role) { create(:role, organization:) }

    context "when role exists and has no assigned members" do
      it "soft-deletes the role" do
        expect { result }.to change { role.reload.deleted_at }.from(nil)
      end

      it "returns success" do
        expect(result).to be_success
        expect(result.role).to eq(role)
      end

      it_behaves_like "produces a security log", "role.deleted" do
        before { result }
      end
    end

    context "when the organization has a sandbox" do
      subject(:result) { described_class.call(role:, actor:) }

      let(:actor) { create(:user) }
      let(:production) { create(:organization, :with_sandbox) }
      let(:role) { create(:role, organization: production, code: "auditor") }
      let(:copy) { create(:role, organization: production.sandbox_organization, code: "auditor") }

      before { copy }

      it "keeps the sandbox's role of the same code" do
        expect(result).to be_success
        expect(copy.reload).not_to be_discarded
        expect(security_logger).not_to have_received(:produce).with(hash_including(organization: production.sandbox_organization))
      end
    end

    context "when another request deleted the role and recreated its code after it was loaded" do
      let(:role) { create(:role, organization:, code: "auditor") }
      # Not the factory: it would return the discarded role of the same code.
      let(:replacement) { Role.create!(organization:, code: "auditor", name: "Auditor", permissions: %w[organization:view]) }

      before do
        role
        Role.find(role.id).discard!
        replacement
      end

      it "answers that the role is not found and keeps the replacement" do
        expect(result.error.error_code).to eq("role_not_found")
        expect(replacement.reload).not_to be_discarded
      end
    end

    context "when the role belongs to a sandbox" do
      let(:role) { create(:role, organization: create(:organization, :sandbox)) }

      it "discards it" do
        expect(result).to be_success
        expect(role.reload).to be_discarded
      end
    end

    context "when role is nil" do
      let(:role) { nil }

      it "returns not found error" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.error_code).to eq("role_not_found")
      end

      it_behaves_like "does not produce a security log" do
        before { result }
      end
    end

    context "when role is predefined" do
      let(:role) { create(:role, :predefined, name: "Finance") }

      it "does not delete the role" do
        expect { result }.not_to change { role.reload.deleted_at }
      end

      it "returns forbidden error" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("predefined_role")
      end

      it_behaves_like "does not produce a security log" do
        before { result }
      end
    end

    context "when role has assigned members" do
      let_it_be(:membership) { create(:membership, organization:) }

      before { create(:membership_role, membership:, role:) }

      it "does not delete the role" do
        expect { result }.not_to change { role.reload.deleted_at }
      end

      it "returns forbidden error" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("role_assigned_to_members")
      end

      it_behaves_like "does not produce a security log" do
        before { result }
      end
    end

    context "when role is mapped to a SCIM group" do
      before { create(:scim_group_role, organization:, role:) }

      it "does not delete the role" do
        expect { result }.not_to change { role.reload.deleted_at }
      end

      it "returns forbidden error" do
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("role_assigned_to_scim_groups")
      end

      it_behaves_like "does not produce a security log" do
        before { result }
      end
    end

    context "when role was mapped to a SCIM group that removed it" do
      before { create(:scim_group_role, organization:, role:).discard! }

      it "soft-deletes the role" do
        expect(result).to be_success
        expect(role.reload.deleted_at).to be_present
      end
    end

    context "when role is assigned only to revoked memberships" do
      let(:membership) { create(:membership, :revoked, organization:) }

      before { create(:membership_role, membership:, role:) }

      it "soft-deletes the role" do
        expect(result).to be_success
        expect(role.reload.deleted_at).to be_present
      end
    end
  end
end
