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

  # Foreign keys to a purged table whose column has no index, on purpose: their tables hold about a thousand rows or
  # fewer in production, so the scan that each deleted parent row runs on them costs less than an index's writes.
  let(:unindexed_foreign_keys) do
    %w[
      billing_segments.pricing_unit_id
      billing_segments.rate_card_rate_id
      catalog_wallet_credit_allocations.catalog_wallet_id
      catalog_wallet_credit_allocations.product_filter_id
      catalog_wallet_credit_allocations.product_id
      catalog_wallet_selectors.product_filter_id
      catalog_wallet_selectors.product_id
      catalog_wallets.contract_id
      entitlement_subscription_feature_removals.contract_id
      integration_mappings.billing_entity_id
      plan_rate_cards.catalog_plan_id
      plan_wallet_credit_allocations.plan_wallet_id
      plan_wallet_credit_allocations.product_filter_id
      plan_wallet_credit_allocations.product_id
      plan_wallets.catalog_plan_id
      rate_phases.rate_override_id
      usage_monitoring_catalog_wallet_triggered_alerts.catalog_wallet_id
      usage_monitoring_contract_alerts.product_filter_id
      usage_monitoring_contract_alerts.product_id
      usage_monitoring_contract_triggered_alerts.contract_id
      x402_settlements.subscription_id
      x402_settlements.wallet_transaction_id
    ]
  end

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
  it "has an index for every foreign key to a purged table, unless left out on purpose" do
    unindexed = plan.foreign_keys
      .select { it.columns.one? && (purged.include?(it.parent) || it.parent == described_class::ROOT) }
      .map { |foreign_key| [foreign_key.child, foreign_key.columns.first] }
      .reject { |table, column| indexed?(table, [column], predicates: [nil, "(#{column} IS NOT NULL)"]) }
      .map { it.join(".") }
      .uniq

    expect(unindexed - unindexed_foreign_keys).to eq([])
    expect(unindexed_foreign_keys - unindexed).to eq([])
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

  def indexed?(table, columns, predicates: [nil])
    indexes.any? do |index_table, index_columns, predicate|
      index_table == table && index_columns.first(columns.size) == columns && predicates.include?(predicate)
    end
  end
end
