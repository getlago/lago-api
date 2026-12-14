# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillableMetricFilter do
  subject(:billable_metric_filter) { build(:billable_metric_filter) }

  it_behaves_like "paper_trail traceable"

  it { is_expected.to belong_to(:billable_metric) }
  it { is_expected.to belong_to(:organization) }
  it { is_expected.to have_many(:filter_values).dependent(:destroy) }
  it { is_expected.to have_many(:charge_filters).through(:filter_values) }
  it { is_expected.to have_many(:product_filter_values) }

  it { is_expected.to validate_presence_of(:key) }
  it { is_expected.to validate_presence_of(:values) }

  describe "default_scope" do
    it "hides discarded filters" do
      kept_filter = create(:billable_metric_filter)
      discarded_filter = create(:billable_metric_filter, deleted_at: Time.current)

      expect(described_class.all).to eq([kept_filter])
      expect(described_class.with_discarded).to match_array([kept_filter, discarded_filter])
    end
  end
end
