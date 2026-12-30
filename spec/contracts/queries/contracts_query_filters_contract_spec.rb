# frozen_string_literal: true

require "rails_helper"

RSpec.describe Queries::ContractsQueryFiltersContract do
  subject(:result) { described_class.new.call(filters) }

  let(:filters) { {} }

  it "is valid without any filter" do
    expect(result.success?).to be(true)
  end

  context "when sync_from_plan is a boolean string" do
    let(:filters) { {sync_from_plan: "false"} }

    it "is valid and coerces it to a boolean" do
      expect(result.success?).to be(true)
      expect(result.to_h[:sync_from_plan]).to be(false)
    end
  end

  context "when sync_from_plan is an empty string" do
    let(:filters) { {sync_from_plan: ""} }

    it "is valid and coerces it to nil" do
      expect(result.success?).to be(true)
      expect(result.to_h[:sync_from_plan]).to be_nil
    end
  end

  context "when sync_from_plan is not a boolean" do
    let(:filters) { {sync_from_plan: "bogus"} }

    it "is invalid" do
      expect(result.success?).to be(false)
      expect(result.errors.to_h).to eq(sync_from_plan: ["must be boolean"])
    end
  end
end
