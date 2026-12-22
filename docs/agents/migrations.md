# Migrations and data fixes

`AGENTS.md` applies too. CI runs every migration on an empty database. RuboCop checks `if_not_exists: true`, concurrent indexes and dropped columns on new migrations.

- Create migrations with the generator. It sets the current `ActiveRecord::Migration[x.y]` version and a real timestamp. Never edit a merged migration.
- [strong_migrations](https://github.com/ankane/strong_migrations) checks every migration. Wrap an operation in `safety_assured` only when you know it is safe.
- An index on an existing table gets its own migration: `disable_ddl_transaction!`, `algorithm: :concurrently`, `if_not_exists: true`, explicit `up` and `down`, and removal of an invalid index left by a failed run. Copy `db/migrate/20261002142357_add_contracts_status_cursor_index.rb`. Columns and indexes never share a migration, except indexes declared inside `create_table`.
- `add_column`, `add_foreign_key` and `add_check_constraint` take `if_not_exists: true`, so a failed migration can be retried. Prefer `add_column` over `change_table`.
- PostgreSQL enum types are created with `create_enum`, named after the table and column (`subscription_on_termination_credit_note`).
- A constraint added with `validate: false` is validated by a second migration in the same PR. If existing rows must be fixed first, register it in `db/not_valid_constraints.yml` with a `validate_by` date, and remove the entry once the constraint is validated (`spec/db/not_valid_constraints_spec.rb` checks both). Pass `column:` to `validate_foreign_key` when a table has several foreign keys to the same table.
- Dropping a column or a table takes two releases: follow `docs/dropping_columns_and_tables.md` (cop `Lago/NoDropColumnOrTable`). Always `self.ignored_columns += [...]`, never `=`.
- Small backfills run in the migration (`Model.unscoped.in_batches.update_all`, as the default scope hides discarded rows). Large ones are a `DatabaseMigrations::*Job` started by a rake task in `lib/tasks/migrations/`, not a job enqueued by a migration. See `app/jobs/database_migrations/backfill_invoices_search_terms_job.rb`.
- A one-off fix of existing data (repairing records, resending webhooks, notices missed by a past bug) is an idempotent rake task with a spec in `spec/lib/tasks/`, not a console or `rails runner` script. Its logic stays in the task file, in a class defined there when it needs one (see `lib/tasks/migrations/wallet_traceability.rake`), never in a service in `app/services`. It runs as a dry run by default (`DRY_RUN=false` applies it) and lists each record with what it would do. See `lib/tasks/customers.rake`.
- SQL views use scenic: `db/views/<name>_v01.sql` with `create_view`, then a new numbered file and `update_view` for each change.

### ClickHouse

- Self-hosted migrations live in `db/clickhouse_migrate/`. ClickHouse Cloud DDL lives in `db/clickhouse_migrate/cloud/NN_*.sql`, run by hand in order when a cluster is created, so a change to an existing Cloud table is a new numbered `ALTER` script, not an edit.
- A table that stores rows of an organization, self-hosted or Cloud, is listed in `Organizations::Purge::CLICKHOUSE_TABLES` with the expression naming its organization, so its deletion purges it. `spec/services/organizations/purge_spec.rb` checks the migrated test database and the Cloud scripts.
- ClickHouse DDL is not transactional: one DDL change per migration, explicit `up` and `down`, `IF NOT EXISTS` and `IF EXISTS` guards.
- Kafka engine tables cannot be altered: drop and recreate the queue table and its materialized view.
