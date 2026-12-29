# frozen_string_literal: true

require "rails_helper"

RSpec.describe OrganizationBillingPause do
  subject(:billing_pause) { build(:organization_billing_pause) }

  describe "associations" do
    it { is_expected.to belong_to(:organization) }
  end

  describe "Scopes" do
    describe ".catching_up" do
      let(:catching_up) { create(:organization_billing_pause) }

      before { create(:organization_billing_pause, :caught_up) }

      it "returns the pauses that are not settled" do
        expect(described_class.catching_up).to eq([catching_up])
      end
    end
  end

  describe "validations" do
    it do
      expect(billing_pause).to validate_presence_of(:started_at)
      expect(billing_pause).to validate_presence_of(:ended_at)
    end
  end
end
