# frozen_string_literal: true

require "rails_helper"

RSpec.describe RateLimiting do
  subject(:rate_limiting) { build(:rate_limiting) }

  describe "enums" do
    it do
      expect(rate_limiting).to define_enum_for(:tag)
        .backed_by_column_of_type(:enum)
        .validating
        .with_values(self_serve_sandbox: "self_serve_sandbox", self_serve_production: "self_serve_production")
    end
  end

  describe "associations" do
    it { expect(rate_limiting).to belong_to(:organization) }
  end

  describe "limits" do
    it "defaults to no override" do
      expect(described_class.new.limits).to eq({})
    end
  end

  describe "unique organization index" do
    subject(:insert) { create(:rate_limiting, organization: existing.organization, tag: "self_serve_sandbox") }

    let(:existing) { create(:rate_limiting) }

    it "refuses a second row for the same organization" do
      expect { insert }.to raise_error(ActiveRecord::RecordNotUnique, /index_rate_limitings_on_organization_id/)
    end
  end
end
