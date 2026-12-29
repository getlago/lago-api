# frozen_string_literal: true

module Organizations
  module Purge
    # The order in which an organization's tables are purged, children before parents, computed from the foreign keys
    # of the schema it runs on, so a new foreign key can never put it in the wrong order. A cycle raises
    # TSort::Cyclic before anything is deleted.
    class Plan
      include TSort

      ForeignKey = Data.define(:child, :parent, :columns)
      Trigger = Data.define(:table, :name, :function)

      # Trigger functions that insert a row into another table when a row is deleted: that table is purged after every
      # table whose trigger calls them. `record_deletion()` writes its tombstone at commit, with the organization id.
      TRIGGER_TABLES = {"record_deletion" => "record_deletions"}.freeze

      DEFAULT_BATCH_SIZE = 1_000

      def initialize(connection: ActiveRecord::Base.connection, tables: TABLES)
        @connection = connection
        @declarations = tables
      end

      # Children first, so every batch leaves the foreign keys valid on its own.
      def tables
        @tables ||= tsort.reverse
      end

      # The parents each purged table is deleted before: the purged tables it references, without itself.
      def graph
        @graph ||= begin
          graph = declarations.keys.index_with { Set.new }

          foreign_keys.each do |foreign_key|
            next if foreign_key.child == foreign_key.parent
            next unless graph.key?(foreign_key.child) && graph.key?(foreign_key.parent)

            graph[foreign_key.child] << foreign_key.parent
          end

          delete_triggers.each do |trigger|
            target = TRIGGER_TABLES[trigger.function]
            next unless target && graph.key?(trigger.table) && graph.key?(target)

            graph[trigger.table] << target
          end

          graph
        end
      end

      # Every foreign key of the schema the app runs on, declared on the parent of a partitioned table, not on its partitions.
      def foreign_keys
        @foreign_keys ||= connection.select_rows(<<~SQL, "Organizations::Purge::Plan").map do |child, parent, columns|
          SELECT child.relname, parent.relname,
            (SELECT string_agg(a.attname, ',' ORDER BY k.position)
             FROM unnest(c.conkey) WITH ORDINALITY AS k(attnum, position)
             JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = k.attnum)
          FROM pg_constraint c
          JOIN pg_class child ON child.oid = c.conrelid
          JOIN pg_class parent ON parent.oid = c.confrelid
          WHERE c.contype = 'f'
            AND c.connamespace = (SELECT oid FROM pg_namespace WHERE nspname = current_schema())
            AND c.conparentid = 0
            AND NOT child.relispartition
          ORDER BY 1, 2, 3
        SQL
          ForeignKey.new(child:, parent:, columns: columns.split(","))
        end
      end

      # Every trigger that fires on a delete in the schema the app runs on.
      def delete_triggers
        @delete_triggers ||= connection.select_rows(<<~SQL, "Organizations::Purge::Plan").map do |table, name, function|
          SELECT t.relname, tg.tgname, p.proname
          FROM pg_trigger tg
          JOIN pg_class t ON t.oid = tg.tgrelid
          JOIN pg_proc p ON p.oid = tg.tgfoid
          WHERE NOT tg.tgisinternal
            AND t.relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = current_schema())
            AND NOT t.relispartition
            AND tg.tgtype & 8 <> 0
          ORDER BY 1, 2
        SQL
          Trigger.new(table:, name:, function:)
        end
      end

      def self_references(table)
        declarations.fetch(table).fetch(:self_references, [])
      end

      def through(table)
        declarations.fetch(table)[:through]
      end

      # The column of `table` that references its `through:` parent.
      def through_column(table)
        parent = through(table)
        columns = foreign_keys.select { it.child == table && it.parent == parent }.map(&:columns)
        raise ArgumentError, "#{table} must have one single-column foreign key to #{parent}" unless columns.one? && columns.first.one?

        columns.first.first
      end

      # The SQL condition on the rows of the organization in `table`, whose id is `$1`, through its parents for a
      # table without `organization_id`.
      def scope(table)
        parent = through(table)
        return "organization_id = $1" unless parent

        column = connection.quote_column_name(through_column(table))
        "#{column} IN (SELECT id FROM #{connection.quote_table_name(parent)} WHERE #{scope(parent)})"
      end

      def key(table)
        declarations.fetch(table).fetch(:key, %w[id])
      end

      def batch_size(table)
        declarations.fetch(table).fetch(:batch_size, DEFAULT_BATCH_SIZE)
      end

      # The base classes stored in `versions.item_type` for the rows of `table`.
      def version_types(table)
        owner_types(table) { it.respond_to?(:paper_trail_options) && it.paper_trail_options.present? }
      end

      # The base classes stored in `active_storage_attachments.record_type` for the rows of `table`.
      def attachment_types(table)
        owner_types(table) { it.reflect_on_all_attachments.any? }
      end

      # The PostgreSQL models of the application, loaded first where they are loaded lazily.
      def self.models
        Rails.autoloaders.main.eager_load_dir(Rails.root.join("app/models").to_s) unless Rails.application.config.eager_load

        ApplicationRecord.descendants.reject { it.abstract_class? || it <= Clickhouse::BaseRecord }
      end

      private

      attr_reader :connection, :declarations

      def owner_types(table, &)
        @models_by_table ||= self.class.models.group_by(&:table_name)
        (@models_by_table[table] || []).select(&).map { it.base_class.name }.uniq.sort
      end

      def tsort_each_node(&)
        graph.keys.sort.each(&)
      end

      def tsort_each_child(table, &)
        graph.fetch(table).sort.each(&)
      end
    end
  end
end
