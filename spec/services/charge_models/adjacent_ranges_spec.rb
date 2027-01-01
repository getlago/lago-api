# frozen_string_literal: true

require "rails_helper"

RSpec.describe ChargeModels::AdjacentRanges do
  describe ".adjacent?" do
    subject(:adjacent) { described_class.adjacent?(ranges) }

    context "when ranges are nil" do
      let(:ranges) { nil }

      it { is_expected.to be(false) }
    end

    context "when there are no ranges" do
      let(:ranges) { [] }

      it { is_expected.to be(false) }
    end

    context "when there is a single range" do
      let(:ranges) { [{from_value: 0, to_value: nil}] }

      it { is_expected.to be(false) }
    end

    context "when each range starts where the previous one ends" do
      let(:ranges) do
        [
          {from_value: 0, to_value: 10},
          {from_value: 10, to_value: 20},
          {from_value: 20, to_value: nil}
        ]
      end

      it { is_expected.to be(true) }
    end

    context "when ranges leave a one-unit step between tiers" do
      let(:ranges) do
        [
          {from_value: 0, to_value: 10},
          {from_value: 11, to_value: 20},
          {from_value: 21, to_value: nil}
        ]
      end

      it { is_expected.to be(false) }
    end

    context "when only some ranges are adjacent" do
      let(:ranges) do
        [
          {from_value: 0, to_value: 10},
          {from_value: 10, to_value: 20},
          {from_value: 21, to_value: nil}
        ]
      end

      it { is_expected.to be(false) }
    end

    context "when bounds are decimal strings of the same value" do
      let(:ranges) do
        [
          {from_value: "0", to_value: "10.5"},
          {from_value: "10.50", to_value: nil}
        ]
      end

      it { is_expected.to be(true) }
    end

    context "when bounds mix integers and decimal strings" do
      let(:ranges) do
        [
          {from_value: 0, to_value: 10},
          {from_value: "10.0", to_value: nil}
        ]
      end

      it { is_expected.to be(true) }
    end
  end
end
