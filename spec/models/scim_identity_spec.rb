# frozen_string_literal: true

require "rails_helper"

RSpec.describe ScimIdentity do
  subject(:scim_identity) { build(:scim_identity) }

  it { expect(described_class).to be_soft_deletable }

  describe "enums" do
    it do
      expect(scim_identity).to define_enum_for(:resource_type)
        .backed_by_column_of_type(:enum)
        .validating
        .with_values(user: "user", group: "group")
        .with_prefix
    end
  end

  describe "associations" do
    it do
      expect(scim_identity).to belong_to(:organization)
    end
  end

  describe "validations" do
    it do
      expect(scim_identity).to validate_presence_of(:resource_id)
    end

    describe "unique indexes" do
      let!(:existing) { create(:scim_identity, external_id: "ext-1") }

      def row(**attributes)
        {
          organization_id: existing.organization_id,
          resource_type: existing.resource_type,
          resource_id: SecureRandom.uuid,
          external_id: "ext-2",
          created_at: Time.current,
          updated_at: Time.current
        }.merge(attributes)
      end

      def insert_row(scope = described_class, **attributes)
        scope.insert_all!([row(**attributes)]) # rubocop:disable Rails/SkipsModelValidations
      end

      it "rejects a second kept identity with the same external id" do
        expect { insert_row(external_id: existing.external_id) }
          .to raise_error(ActiveRecord::RecordNotUnique)
      end

      it "rejects a second kept identity with the same resource id" do
        expect { insert_row(resource_id: existing.resource_id) }
          .to raise_error(ActiveRecord::RecordNotUnique)
      end

      it "allows the same external id and resource id for another resource type" do
        other_type = existing.resource_type_user? ? "group" : "user"

        expect do
          insert_row(resource_type: other_type, external_id: existing.external_id, resource_id: existing.resource_id)
        end.to change(described_class, :count).by(1)
      end

      it "allows the same external id and resource id in another organization" do
        other_organization = create(:organization)

        expect do
          insert_row(organization_id: other_organization.id, external_id: existing.external_id, resource_id: existing.resource_id)
        end.to change(described_class.unscoped, :count).by(1)
      end

      it "allows duplicates of a discarded identity" do
        existing.discard!

        expect do
          insert_row(external_id: existing.external_id, resource_id: existing.resource_id)
        end.to change(described_class.with_discarded, :count).by(1)
      end

      it "rejects a second kept identity with the same user name in another case" do
        expect { insert_row(scim_user_name: existing.scim_user_name.upcase) }
          .to raise_error(ActiveRecord::RecordNotUnique)
      end

      it "allows the user name of a discarded identity" do
        existing.discard!

        expect { insert_row(scim_user_name: existing.scim_user_name) }
          .to change(described_class.with_discarded, :count).by(1)
      end

      it "allows several kept identities without user name" do
        insert_row(scim_user_name: nil, external_id: "ext-3")

        expect { insert_row(scim_user_name: nil, external_id: "ext-4") }.to change(described_class, :count).by(1)
      end

      it "allows several kept identities without external id" do
        insert_row(external_id: nil)

        expect { insert_row(external_id: nil) }.to change(described_class, :count).by(1)
      end

      it "rejects an identity without organization" do
        expect { insert_row(organization_id: SecureRandom.uuid) }
          .to raise_error(ActiveRecord::InvalidForeignKey)
      end
    end
  end
end
