# frozen_string_literal: true

require "rails_helper"

RSpec.describe ScimGroupMember do
  subject(:scim_group_member) { build(:scim_group_member) }

  it { expect(described_class).to be_soft_deletable }

  describe "associations" do
    it do
      expect(scim_group_member).to belong_to(:organization)
      expect(scim_group_member).to belong_to(:scim_group)
      expect(scim_group_member).to belong_to(:membership)
    end

    it "loads a discarded group" do
      scim_group_member = create(:scim_group_member)
      scim_group_member.scim_group.discard!

      expect(described_class.find(scim_group_member.id).scim_group).to eq(scim_group_member.scim_group)
    end
  end

  describe "validations" do
    describe "database constraints" do
      let(:organization) { create(:organization) }
      let(:scim_group) { create(:scim_group, organization:) }
      let(:membership) { create(:membership, organization:) }

      def row(**attributes)
        {
          organization_id: organization.id,
          scim_group_id: scim_group.id,
          membership_id: membership.id,
          created_at: Time.current,
          updated_at: Time.current
        }.merge(attributes)
      end

      def insert_row(scope = described_class, **attributes)
        scope.insert_all!([row(**attributes)]) # rubocop:disable Rails/SkipsModelValidations
      end

      it "accepts a group and a membership of the same organization" do
        expect { insert_row }.to change(described_class, :count).by(1)
      end

      it "rejects a membership of another organization" do
        other_membership = create(:membership)

        expect { insert_row(membership_id: other_membership.id) }
          .to raise_error(ActiveRecord::InvalidForeignKey, /scim_group_members_membership_fk/)
      end

      it "rejects a group of another organization" do
        other_group = create(:scim_group)

        expect { insert_row(scim_group_id: other_group.id) }
          .to raise_error(ActiveRecord::InvalidForeignKey, /scim_group_members_scim_group_fk/)
      end

      it "rejects a second kept row for the same group and membership" do
        insert_row

        expect { insert_row }.to raise_error(ActiveRecord::RecordNotUnique)
      end

      it "allows a duplicate of a discarded row" do
        insert_row(described_class.with_discarded, deleted_at: Time.current)

        expect { insert_row }.to change(described_class.with_discarded, :count).by(1)
      end
    end
  end
end
