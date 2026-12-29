# frozen_string_literal: true

require "rails_helper"

RSpec.describe AppliedUsageThreshold do
  subject(:applied_usage_threshold) { build(:applied_usage_threshold) }

  it { is_expected.to belong_to(:usage_threshold) }
  # The monetized amounts read the invoice currency, so a nil invoice cannot be validated.
  it { is_expected.to belong_to(:invoice).without_validating_presence }
  it { is_expected.to belong_to(:organization) }

  describe "associations" do
    it "keeps the usage threshold once it is discarded" do
      applied_usage_threshold = create(:applied_usage_threshold)
      applied_usage_threshold.usage_threshold.discard!

      expect(applied_usage_threshold.reload.usage_threshold).to be_present
    end
  end

  describe "validations" do
    describe "of usage_threshold_id uniqueness" do
      let(:existing) { create(:applied_usage_threshold) }

      it "refuses the same usage threshold twice on an invoice" do
        duplicate = build(:applied_usage_threshold, usage_threshold: existing.usage_threshold, invoice: existing.invoice)

        expect(duplicate).not_to be_valid
        expect(duplicate.errors.where(:usage_threshold_id, :taken)).to be_present
      end

      it "accepts the same usage threshold on another invoice" do
        other_invoice = create(:invoice, organization: existing.organization)
        applied_usage_threshold = build(:applied_usage_threshold, usage_threshold: existing.usage_threshold, invoice: other_invoice)

        expect(applied_usage_threshold).to be_valid
      end
    end
  end
end
