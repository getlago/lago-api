# frozen_string_literal: true

require "rails_helper"

RSpec.describe Lago::StructureLoad do
  describe ".flags" do
    it "loads the PostgreSQL structure in a single transaction when the variable is true" do
      expect(described_class.flags(value: "true")).to eq({"postgresql" => ["--single-transaction"]})
    end

    it "adds no flag when the variable is unset, empty or false" do
      expect([nil, "", "false"].map { described_class.flags(value: it) }).to all(eq({}))
    end

    it "reads LAGO_STRUCTURE_LOAD_SINGLE_TRANSACTION" do
      stub_const("ENV", ENV.to_h.merge("LAGO_STRUCTURE_LOAD_SINGLE_TRANSACTION" => "true"))

      expect(described_class.flags).to eq({"postgresql" => ["--single-transaction"]})
    end
  end
end
