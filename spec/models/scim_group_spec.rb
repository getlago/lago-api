# frozen_string_literal: true

require "rails_helper"

RSpec.describe ScimGroup do
  subject(:scim_group) { build(:scim_group) }

  it { expect(described_class).to be_soft_deletable }

  describe "associations" do
    it do
      expect(scim_group).to belong_to(:organization)
      expect(scim_group).to have_many(:scim_group_members)
      expect(scim_group).to have_many(:scim_group_roles)
    end
  end

  describe "Scopes" do
    describe "default scope" do
      it "hides discarded groups" do
        kept = create(:scim_group)
        create(:scim_group, organization: kept.organization).discard!

        expect(described_class.where(organization: kept.organization)).to eq([kept])
      end
    end
  end

  describe "validations" do
    it do
      expect(scim_group).to validate_presence_of(:display_name)
    end
  end
end
