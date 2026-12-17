# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invite do
  subject(:invite) { create(:invite) }

  let_it_be(:organization) { create_default(:organization) }

  it_behaves_like "paper_trail traceable"

  describe "associations" do
    it do
      expect(invite).to belong_to(:organization)
      expect(invite).to belong_to(:recipient).class_name("Membership").with_foreign_key(:membership_id).optional
    end
  end

  describe "#existing_user?" do
    context "when a user with the invited email exists" do
      before { create(:user, email: invite.email) }

      it "returns true" do
        expect(invite).to be_existing_user
      end
    end

    context "when a user with the invited email exists with a different case" do
      subject(:invite) { create(:invite, email: "Invited@example.com") }

      before { create(:user, email: "invited@example.com") }

      it "returns true" do
        expect(invite).to be_existing_user
      end
    end

    context "when the invite spells the user's composed email decomposed" do
      subject(:invite) { create(:invite, email: "Joa\u0303o@example.com") }

      before { create(:user, email: "jo\u00E3o@example.com") }

      it "returns true" do
        expect(invite).to be_existing_user
      end
    end

    context "when no user with the invited email exists" do
      it "returns false" do
        expect(invite).not_to be_existing_user
      end
    end
  end

  describe "#mark_as_revoked" do
    it "revokes the invite with a Time" do
      freeze_time do
        expect { invite.mark_as_revoked! }
          .to change { invite.reload.status }.from("pending").to("revoked")
          .and change(invite, :revoked_at).from(nil).to(Time.current)
      end
    end
  end

  describe "#mark_as_accepted" do
    it "accepts the invite with a Time" do
      freeze_time do
        expect { invite.mark_as_accepted! }
          .to change { invite.reload.status }.from("pending").to("accepted")
          .and change(invite, :accepted_at).from(nil).to(Time.current)
      end
    end
  end

  describe "normalizations" do
    it "sanitizes email on assignment" do
      invite = build(:invite, email: " hello@some\u200Bthing\u2013other.com ")
      expect(invite.email).to eq("hello@something-other.com")
    end
  end

  describe "validations" do
    subject(:invite) { build(:invite, organization:) }

    let_it_be(:organization) { create_default(:organization) }
    let!(:role) { create(:role, :custom, organization:) }

    before { create(:role, :admin) }

    it { is_expected.to be_valid }

    context "with wrong email format" do
      before { invite.email = "wrong" }

      it { is_expected.not_to be_valid }
    end

    context "without email" do
      before { invite.email = nil }

      it { is_expected.not_to be_valid }
    end

    context "when roles is empty" do
      before { invite.roles = [] }

      it { is_expected.to be_valid }
    end

    context "when all roles exist in the organization" do
      before { invite.roles = [role.name.swapcase, "Admin"] }

      it { is_expected.to be_valid }
    end
  end
end
