# frozen_string_literal: true

require "rails_helper"

RSpec.describe Organizations::Purge::Plan do
  subject(:plan) { described_class.new(tables:) }

  let(:tables) do
    {
      "purge_spec_children" => {self_references: %w[sibling_id]},
      "purge_spec_grandchildren" => {through: "purge_spec_children"},
      "purge_spec_parents" => {},
      "purge_spec_tags" => {}
    }
  end

  # The tables live in the example's transaction, which drops them.
  before do
    ActiveRecord::Base.connection.execute(<<~SQL)
      CREATE TABLE purge_spec_parents (id uuid PRIMARY KEY, organization_id uuid NOT NULL REFERENCES organizations);
      CREATE TABLE purge_spec_tags (id uuid PRIMARY KEY, organization_id uuid NOT NULL);
      CREATE TABLE purge_spec_children (
        id uuid PRIMARY KEY,
        organization_id uuid NOT NULL,
        parent_id uuid REFERENCES purge_spec_parents,
        sibling_id uuid REFERENCES purge_spec_children
      );
      CREATE TABLE purge_spec_grandchildren (id uuid PRIMARY KEY, child_id uuid NOT NULL REFERENCES purge_spec_children);
    SQL
  end

  describe "#tables" do
    it "puts children before their parents, then breaks ties on the table name" do
      expect(plan.tables).to eq(%w[purge_spec_tags purge_spec_grandchildren purge_spec_children purge_spec_parents])
    end

    context "with a table whose trigger writes a tombstone" do
      let(:tables) { {"purge_spec_parents" => {}, "record_deletions" => {}} }

      before do
        ActiveRecord::Base.connection.execute(<<~SQL)
          CREATE CONSTRAINT TRIGGER purge_spec_deletions AFTER DELETE ON purge_spec_parents
          DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION record_deletion();
        SQL
      end

      it "purges the tombstones after it" do
        expect(plan.tables).to eq(%w[purge_spec_parents record_deletions])
      end
    end

    context "with a cycle between two purged tables" do
      before do
        ActiveRecord::Base.connection.execute(<<~SQL)
          ALTER TABLE purge_spec_parents ADD COLUMN child_id uuid REFERENCES purge_spec_children;
        SQL
      end

      it "raises before anything is deleted" do
        expect { plan.tables }.to raise_error(TSort::Cyclic)
      end
    end
  end

  describe "#scope" do
    it "filters on organization_id, or through the parents of a table without it" do
      expect(plan.scope("purge_spec_children")).to eq("organization_id = $1")
      expect(plan.scope("purge_spec_grandchildren"))
        .to eq('"child_id" IN (SELECT id FROM "purge_spec_children" WHERE organization_id = $1)')
    end
  end

  describe "#through_column" do
    let(:tables) { {"purge_spec_children" => {through: "purge_spec_tags"}, "purge_spec_tags" => {}} }

    it "raises when the table has no foreign key to its parent" do
      expect { plan.through_column("purge_spec_children") }.to raise_error(ArgumentError, /purge_spec_children/)
    end
  end

  describe "#self_references, #key and #batch_size" do
    let(:tables) { {"purge_spec_children" => {self_references: %w[sibling_id], key: %w[id organization_id], batch_size: 10}} }

    it "reads the declaration, with defaults" do
      expect(plan.self_references("purge_spec_children")).to eq(%w[sibling_id])
      expect(plan.key("purge_spec_children")).to eq(%w[id organization_id])
      expect(plan.batch_size("purge_spec_children")).to eq(10)

      default = described_class.new(tables: {"purge_spec_tags" => {}})
      expect(default.self_references("purge_spec_tags")).to eq([])
      expect(default.key("purge_spec_tags")).to eq(%w[id])
      expect(default.batch_size("purge_spec_tags")).to eq(1_000)
    end
  end

  describe "#version_types and #attachment_types" do
    it "lists the base classes of the table's models that have versions or attachments" do
      expect(plan.version_types("integrations")).to eq(["Integrations::BaseIntegration"])
      expect(plan.attachment_types("invoices")).to eq(["Invoice"])
      expect(plan.attachment_types("customers")).to eq([])
    end
  end
end
