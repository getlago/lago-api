# frozen_string_literal: true

require "rails_helper"

# Reads the catalog of the test database: a table, a foreign key, an index or a trigger added without its purge
# declaration fails here, with the tables named.
RSpec.describe Organizations::Purge do
  let(:connection) { ActiveRecord::Base.connection }
  let(:plan) { described_class::Plan.new }
  let(:purged) { described_class::TABLES.keys }
  let(:purged_by_owner) { described_class::PURGED_BY_OWNER.keys }
  let(:kept) { described_class::KEPT.keys }
  let(:declared) { [*purged, *purged_by_owner, *kept, described_class::ROOT] }

  let(:tables) do
    connection.select_values(<<~SQL)
      SELECT relname FROM pg_class
      WHERE relkind IN ('r', 'p') AND relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = current_schema()) AND NOT relispartition
      ORDER BY 1
    SQL
  end

  # The valid indexes of the schema: their table, their columns (`(expression)` for an expression) and their predicate.
  let(:indexes) do
    connection.select_rows(<<~SQL).map { |table, columns, predicate| [table, columns.split(","), predicate] }
      SELECT c.relname,
        (SELECT string_agg(coalesce(a.attname, '(expression)'), ',' ORDER BY k.position)
         FROM unnest(i.indkey::int2[]) WITH ORDINALITY AS k(attnum, position)
         LEFT JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum = k.attnum),
        pg_get_expr(i.indpred, i.indrelid)
      FROM pg_index i
      JOIN pg_class c ON c.oid = i.indrelid
      WHERE i.indisvalid AND c.relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = current_schema())
    SQL
  end

  let(:tables_with_organization_id) do
    connection.select_values(<<~SQL)
      SELECT c.relname FROM pg_class c
      JOIN pg_attribute a ON a.attrelid = c.oid AND a.attname = 'organization_id' AND NOT a.attisdropped
      WHERE c.relkind IN ('r', 'p') AND c.relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = current_schema()) AND NOT c.relispartition
    SQL
  end

  it "declares every table as purged, purged by its owner or kept, once" do
    expect(tables - declared).to eq([])
    expect(declared - tables).to eq([])
    expect(declared.tally.select { |_, n| n > 1 }.keys).to eq([])
  end

  it "declares the self references of every purged table, all nullable" do
    actual = plan.foreign_keys.select { it.child == it.parent && purged.include?(it.child) }
      .flat_map { |foreign_key| foreign_key.columns.map { "#{foreign_key.child}.#{it}" } }
    declarations = purged.flat_map { |table| plan.self_references(table).map { "#{table}.#{it}" } }

    expect(actual - declarations).to eq([])
    expect(declarations - actual).to eq([])

    not_null = declarations.select do |reference|
      table, column = reference.split(".")
      connection.columns(table).find { it.name == column }&.null == false
    end
    expect(not_null).to eq([])
  end

  it "reaches the organization of every purged table, by its organization_id or through a purged parent" do
    without_scope = purged.reject { tables_with_organization_id.include?(it) || plan.through(it) }
    expect(without_scope).to eq([])

    wrong_parents = purged.select { plan.through(it) }.reject do |table|
      parent = plan.through(table)
      purged.include?(parent) && plan.foreign_keys.one? { it.child == table && it.parent == parent && it.columns.one? }
    end
    expect(wrong_parents).to eq([])

    expect(purged.select { plan.through(it) && tables_with_organization_id.include?(it) }).to eq([])
  end

  it "orders the purged tables without a cycle" do
    expect { plan.tables }.not_to raise_error
    expect(plan.tables).to match_array(purged)
  end

  it "keeps no table that references a purged one" do
    referencing = plan.foreign_keys.select do |foreign_key|
      kept.include?(foreign_key.child) && (purged.include?(foreign_key.parent) || foreign_key.parent == described_class::ROOT)
    end
    expect(referencing.map { "#{it.child}.#{it.columns.join(",")}" }).to eq([])
  end

  # The batch filter is `organization_id` or the `through:` column, and its DELETE finds the rows by their key.
  it "has an index for the batches of every purged table" do
    unindexed = purged.flat_map do |table|
      filter = plan.through(table) ? [plan.through_column(table)] : %w[organization_id]
      key = plan.key(table)

      [filter, (key unless key == %w[tableoid ctid])].compact
        .reject { indexed?(table, it) }
        .map { "#{table}(#{it.join(", ")})" }
    end
    expect(unindexed).to eq([])
  end

  # Each deleted parent row makes PostgreSQL look for its children on every foreign key that references it. A partial
  # index skips only the rows without a parent.
  it "has an index for every foreign key to a purged table" do
    unindexed = plan.foreign_keys
      .select { it.columns.one? && (purged.include?(it.parent) || it.parent == described_class::ROOT) }
      .map { |foreign_key| [foreign_key.child, foreign_key.columns.first] }
      .reject { |table, column| indexed?(table, [column], predicates: [nil, "(#{column} IS NOT NULL)"]) }
      .map { it.join(".") }
      .uniq

    expect(unindexed).to eq([])
  end

  it "knows every delete trigger of a purged table" do
    unknown = plan.delete_triggers.select do |trigger|
      purged.include?(trigger.table) && !described_class::Plan::TRIGGER_TABLES.key?(trigger.function)
    end
    expect(unknown.map { "#{it.table}.#{it.name}" }).to eq([])
  end

  it "maps every model with versions or attachments to a declared table" do
    owners = described_class::Plan.models.select do |model|
      (model.respond_to?(:paper_trail_options) && model.paper_trail_options.present?) ||
        model.reflect_on_all_attachments.any?
    end

    expect(owners.reject { declared.include?(it.table_name) }.map(&:name)).to eq([])
  end

  it "lists every ClickHouse table that stores rows of an organization", clickhouse: true do
    listed = described_class::CLICKHOUSE_TABLES.keys

    # Self-hosted, as migrated in the test database: Kafka tables and materialized views store nothing.
    self_hosted = Clickhouse::BaseRecord.connection.select_values(<<~SQL)
      SELECT DISTINCT table FROM system.columns
      WHERE database = currentDatabase() AND name = 'organization_id'
        AND table IN (SELECT name FROM system.tables WHERE database = currentDatabase() AND engine NOT IN ('Kafka', 'MaterializedView'))
    SQL

    # Cloud: every table its scripts create, after their renames and drops.
    cloud = Rails.root.glob("db/clickhouse_migrate/cloud/*.sql").sort.each_with_object(Set.new) do |file, tables|
      sql = file.read
      tables.merge(sql.scan(/CREATE TABLE (?:IF NOT EXISTS )?(?:\w+\.)?(\w+)/i).flatten)
      sql.scan(/RENAME TABLE (?:\w+\.)?(\w+) TO (?:\w+\.)?(\w+)/i).each { |from, to| tables.delete(from) << to }
      tables.subtract(sql.scan(/DROP TABLE (?:IF EXISTS )?(?:\w+\.)?(\w+)/i).flatten)
    end

    expect(self_hosted - listed).to eq([])
    expect(cloud.to_a - listed).to eq([])
    expect(listed - self_hosted - cloud.to_a).to eq([])
  end

  def indexed?(table, columns, predicates: [nil])
    indexes.any? do |index_table, index_columns, predicate|
      index_table == table && index_columns.first(columns.size) == columns && predicates.include?(predicate)
    end
  end
end
