# frozen_string_literal: true

require "rails_helper"

RSpec.describe ScimGroupRole do
  subject(:scim_group_role) { build(:scim_group_role) }

  it { expect(described_class).to be_soft_deletable }

  describe "associations" do
    it do
      expect(scim_group_role).to belong_to(:organization)
      expect(scim_group_role).to belong_to(:scim_group)
      expect(scim_group_role).to belong_to(:role)
    end

    it "loads a discarded group and a discarded role" do
      scim_group_role = create(:scim_group_role)
      scim_group_role.scim_group.discard!
      scim_group_role.role.discard!

      reloaded = described_class.find(scim_group_role.id)

      expect(reloaded.scim_group).to eq(scim_group_role.scim_group)
      expect(reloaded.role).to eq(scim_group_role.role)
    end
  end

  describe "validations" do
    subject(:scim_group_role) { build(:scim_group_role, organization: create(:organization)) }

    it "accepts a role of the same organization" do
      expect(scim_group_role).to be_valid
    end

    it "rejects a role of another organization" do
      scim_group_role.role = create(:role)

      expect(scim_group_role).not_to be_valid
      expect(scim_group_role.errors[:role]).to include("invalid_value")
    end

    it "rejects an update to a role of another organization" do
      scim_group_role.save!

      scim_group_role.role = create(:role)

      expect(scim_group_role).not_to be_valid
      expect(scim_group_role.errors[:role]).to include("invalid_value")
    end

    it "rejects a discarded role" do
      scim_group_role.role = create(:role, organization: scim_group_role.organization, deleted_at: Time.current)

      expect(scim_group_role).not_to be_valid
      expect(scim_group_role.errors[:role]).to include("invalid_value")
    end

    it "rejects a change to a discarded role" do
      scim_group_role.save!

      scim_group_role.role = create(:role, organization: scim_group_role.organization, deleted_at: Time.current)

      expect(scim_group_role).not_to be_valid
      expect(scim_group_role.errors[:role]).to include("invalid_value")
    end

    it "keeps a saved row valid once its role is discarded" do
      scim_group_role.save!
      scim_group_role.role.discard!

      expect(scim_group_role.reload).to be_valid
      expect(scim_group_role.role).to be_discarded
    end

    it "accepts a predefined role without organization" do
      scim_group_role.role = create(:role, :admin)

      expect(scim_group_role).to be_valid
    end

    it "does not add a role error when the role is missing" do
      scim_group_role.role = nil

      expect(scim_group_role).not_to be_valid
      expect(scim_group_role.errors.where(:role, :invalid_value)).to be_empty
    end

    describe "database constraints" do
      let(:organization) { create(:organization) }
      let(:scim_group) { create(:scim_group, organization:) }
      let(:role) { create(:role, organization:) }

      def row(**attributes)
        {
          organization_id: organization.id,
          scim_group_id: scim_group.id,
          role_id: role.id,
          created_at: Time.current,
          updated_at: Time.current
        }.merge(attributes)
      end

      def insert_row(scope = described_class, **attributes)
        scope.insert_all!([row(**attributes)]) # rubocop:disable Rails/SkipsModelValidations
      end

      it "rejects a group of another organization" do
        other_group = create(:scim_group)

        expect { insert_row(scim_group_id: other_group.id) }
          .to raise_error(ActiveRecord::InvalidForeignKey, /scim_group_roles_scim_group_fk/)
      end

      it "rejects a second kept row for the same group and role" do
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
