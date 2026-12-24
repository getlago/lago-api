# AGENTS.md

Rails backend of [Lago](https://github.com/getlago/lago). PostgreSQL and Redis are required; ClickHouse, Kafka and a premium license are optional, so code must also work without them.

This repository is public. Code, comments, specs, commits and PRs must not contain customer data, secrets or internal URLs, and ticket IDs stay out of code and comments.

## Topic files

Read the matching file in `docs/agents/` before working on its topic:

| Topic | File |
|---|---|
| Writing or changing specs | `specs.md` |
| Migrations, backfills, one-off data fixes, ClickHouse DDL | `migrations.md` |
| Native v2 controllers and serializers, V2 webhook bodies, error codes and validation `meta` | `rest-api-v2.md` |
| Contracts, rate cards, billing operations and segments, contract wallets, prepaid credit applied to any invoice | `contract-billing.md` |
| Sandbox organizations, self-serve signup and activation, members, roles, login methods, premium integrations, feature flags, payment providers, PDFs, customer emails | `sandbox-and-self-serve.md` |
| Running commands from a git worktree or without Docker | `worktrees.md` |

## Commands

The app runs with Docker Compose from [getlago/lago](https://github.com/getlago/lago), where `lago` is an alias for `docker compose -f docker-compose.dev.yml`. Run commands in the `api` service: only it sets `DATABASE_TEST_URL` to `lago_test`. In a worker container the test environment falls back to the development database `lago`, and the suite empties it.

| Task | Command |
|---|---|
| Run specs | `lago exec api bundle exec rspec spec/path/to_spec.rb:42` |
| Lint | `lago exec api bundle exec rubocop -a <changed files>` |
| Create a migration | `lago exec api bin/rails g migration AddStatusToContracts` |
| Migrate PostgreSQL and ClickHouse | `lago exec api bin/rails db:migrate` |
| Dump `schema.graphql` and `schema.json` | `lago exec api bin/rails graphql:schema:dump` |
| Refresh model annotations | `lago exec api bundle exec annotaterb models` |
| Normalize locale files | `lago exec api bundle exec i18n-tasks normalize` |

Before finishing a change:

- The specs that cover it pass, and only those run. A run counts only when its summary shows the expected number of examples and no "errors occurred outside of examples". CI runs the full suite, lints the changed `.rb` files and runs `bin/rails zeitwerk:check`.
- `rubocop -a` passes on the changed files. RuboCop includes the custom cops in `dev/cops`, so this file does not repeat what they check.
- The generated files are regenerated and committed: `db/structure.sql` and the model annotations after a migration (`db:migrate` updates both), `schema.graphql` and `schema.json` after any GraphQL change (a new permission, enum value or webhook type included), and hand-edited `config/locales/**/*.yml` after `i18n-tasks normalize`. Never edit the schema files or annotations by hand, and revert changes that do not come from your change, such as annotation churn or a `db/structure.sql` dumped from a local or test database.
- A convention the change adds, or a rule it makes wrong, is updated in this file or its topic file in the same PR.

## Ground rules

- **Tenancy.** Load tenant data through its organization: `current_organization.customers.find_by(...)` or `Model.where(organization:)`. Every new table has a `NOT NULL` `organization_id` with a foreign key, not an organization reached `through:` another table. The one exception is `organization_deletion_requests`, which has no foreign key so that it outlives the organization it purges. `spec/organization_id_column_spec.rb` only checks that the column exists; its skip list holds authentication data written before any organization exists and tables older than the rule, nothing else, each with a comment saying why. Every new table is also declared in `Organizations::Purge::TABLES`, which says how an organization's deletion purges it (its self reference columns to clear; `through:` a parent only for an older table without `organization_id`), or in `KEPT` with the reason it stays; a table purged by `organization_id` needs a non-partial index led by that column, and a foreign key to `organizations` or to a purged table an index led by its column (full, or partial on `<column> IS NOT NULL`). `spec/services/organizations/purge_spec.rb` checks these against the catalog.
- **Money.** Amounts are integer `*_amount_cents` columns next to a currency. Keep unrounded values as `BigDecimal` (`precise_*_amount_cents`) and round once, at the end. Never use `Float` for money.
- **Dates.** Billing dates follow the customer timezone (`customer.applicable_timezone`, `*_in_customer_timezone` helpers), not `Time.zone`, UTC or a bare `.to_date`. Subscription billing periods come from `Subscriptions::DatesService`. Contract rate cards follow their own timezone snapshot, and shared catalog rate dates are stored in UTC (`docs/agents/contract-billing.md`).
- **Compatibility.** SDKs, lago-front and customers rely on the REST API, the webhook payloads and the GraphQL schema. Add optional fields and parameters; do not rename or remove existing ones.
- **Breaking changes.** Before rejecting input that the API accepts today (a new validation, a tighter limit, a stricter format), check how production requests and data use it. When the input is in use, keep accepting it or put the change behind a setting, and say in the PR what was checked.
- **Rolling deploys.** Jobs enqueued by the previous version run on the new one, so a renamed job class or a changed `perform` signature keeps accepting old jobs for one release. A new validation accepts existing rows (`validates :email, ..., if: :email_changed?`).
- **Ruby version.** A change to `.ruby-version` or the `Gemfile` `ruby` requirement also moves the lago-packages base images pinned by digest in [getlago/lago](https://github.com/getlago/lago) `docker/Dockerfile` (`API_BUILD_IMAGE`, `RUNTIME_IMAGE`) to a base that ships that Ruby.
- **Input.** Cast and validate input before using it (`ActiveModel::Type::Boolean.new.cast`, enum values). Bad input returns a validation error, never a 500. Never interpolate input into SQL: use bind parameters or `connection.quote`.
- **Feature gating.** Premium features check `License.premium?`. Premium integrations check `organization.<integration>_enabled?` (`Organization::PREMIUM_INTEGRATIONS`), which includes the license check. A rollout flag is declared in `app/config/feature_flags.yaml`, with a description and owners, and read with `organization.feature_flag_enabled?(:name)`. Self-serve is gated by `Lago::SelfServe.enabled?` (see `sandbox-and-self-serve.md`). An organization pending deletion, or its sandbox (`Organization#pending_deletion?`), is refused first, with `organization_pending_deletion`, by the same two gates, the customer portal (`AuthenticableCustomerPortalUser`), the agent storefront (`Agents::BaseController`, `FindsAgentStorefront`) and SCIM (`Scim::BaseController`, 403 `Forbidden`); `LinkSandboxService` refuses to link it, the subscription and contract create services and order execution refuse it, every clock that starts new billing skips it (`Organization.pending_deletion`), and the contract billing clocks still bill its final coverage, unless its billing is paused (`Organization#billing_paused?`), which leaves it with no final invoice: `deletion_requested_at` is written only by `Admin::RequestOrganizationDeletionService`, on the production and its sandbox, which expires their API key cache the same way.
- **Scope.** Keep the diff to the task, and look for an existing helper before writing a new one. A bug fix also covers its sibling paths: REST and GraphQL, create and update services, the PostgreSQL and ClickHouse event stores.

## Services

Business logic, and every create, update or delete of a model, lives in a service in `app/services`, except one-off data fixes (see `migrations.md`). Model a new one on `app/services/x402/connections/create_service.rb`. `Webhooks::*` services, `CacheService` subclasses and the payment provider services built on `TypedResults` follow their own base classes: do not copy them.

- `<Namespace>::<Action>Service` inherits `BaseService`, stores its keyword arguments in instance variables with private `attr_reader`s, calls `super`, declares `Result = BaseResult[:customer]` (or `BaseResult`), and has one public method, `call`, which returns `result`.
- Callers use `Service.call(...)`, or `Service.call!(...)` to raise `BaseService::FailedResult` on failure.
- Fail early with `return result.not_found_failure!(resource: "customer")`. User errors use `single_validation_failure!(field:, error_code:)`, `validation_failure!(errors:)`, `record_validation_failure!(record:)`, or `forbidden_failure!(code:)` when the license, the plan, the caller's rights or a record's state refuse the action. New code does not use `not_allowed_failure!`. `gone_failure!` (410) and `conflict_failure!` (409) render in v1 only: v2 and GraphQL raise on them. Error codes are snake_case tokens (`value_is_invalid`), not sentences. `forbidden_failure!` defaults to `feature_unavailable`. A service whose codes are already sentences, and validation `meta`, follow `docs/agents/rest-api-v2.md`.
- `service_failure!` and unknown failures become a 500: keep them for real server errors.
- Never drop the failure of an inner service: pass it on with `result.fail_with_error!(inner_result.error)`, or use `call!`.
- Inside a transaction, enqueue jobs with `SomeJob.perform_after_commit(...)` or an `after_commit {}` block, also in methods called from the transaction. Roll back by raising: `ActiveRecord::Rollback` is ignored when an outer transaction exists.
- Serialize concurrent work on a customer with `Customers::LockService`, inside a transaction. A lock not built on `BaseLockService` polls with the query cache off and clears it once held, or a check repeated under the lock reads the cached answer from before it.
- A uniqueness validation can pass for two concurrent requests. Rescue `ActiveRecord::RecordNotUnique` with `unique_index_failure!(e, "<index name>" => :field)`, which answers `value_already_exist` and raises any other violation. A duplicate `external_id` answers `value_already_exists` instead: compare `violated_unique_index(e)` with its index, as `Contracts::CreateService` does.

## Jobs

- A job that runs one service has its name with `Job` (`Contracts::ActivateJob`), takes positional arguments (records or ids) and calls `Service.call!`. See `app/jobs/contracts/activate_job.rb`.
- `ApplicationJob` sets Sidekiq `retry: 0`. Retries only come from `retry_on` (lock errors, `LagoHttpClient::HttpError`, `BaseService::ThrottlingError`) or an explicit `sidekiq_options retry:`; any other error sends the job to the dead set.
- Use an existing queue. A new queue needs a config in `config/sidekiq/`, a start script in `scripts/` and its own `SIDEKIQ_<NAME>` flag, with a fallback to a queue the default worker reads.
- Jobs are idempotent, and a retry resumes committed but unfinished work (such as a generating invoice), even when the original operation is no longer pending. Add `unique` (usually `:until_executed, on_conflict: :log`) when the same job can be enqueued twice. Enqueue many jobs with `ApplicationJob.perform_all_later`, which raises for unique jobs.
- A new webhook `resource.action` needs a `Webhooks::<Resources>::<Action>Service` (see `app/services/webhooks/customers/created_service.rb`), an entry in `SendWebhookJob::WEBHOOK_SERVICES` and in `config/webhook_event_types.yml`, then a GraphQL schema dump. Send it with `SendWebhookJob.perform_after_commit("resource.action", record)`.

## REST API

- Controllers inherit `Api::V1::BaseController` (`Api::V2::BaseController` for a native v2 one, see `rest-api-v2.md`), load records through `current_organization` and call a service. See `app/controllers/api/v1/usage_attribution_types_controller.rb`.
- Every controller has a `resource_name` from `ApiKey::RESOURCES`, or every API key of an organization with the `api_permissions` integration gets a 403. Only the `"requires API permission"` shared example catches it.
- Look records up with `find_by` and answer `not_found_error(resource: "alert")`.
- Render failures with `render_error_response(result)`, records with `::V1::<Model>Serializer`, and lists with `::CollectionSerializer` and `pagination_metadata`. `create` returns 200.
- Shared routes go in `config/routes/shared_api.rb`, also served under `/api/v2` as beta.
- Mask secret parameters in API logs with `filter_audit_log_params!` and secrets in the response body with `filter_audit_log_response!` (exact key name, any depth).
- The admin namespace (`app/controllers/admin`, `X-Admin-API-Key` against `ADMIN_API_KEY`) is drawn only in local environments, except one self-serve route. `ADMIN_API_KEY` can add any user to any organization: never hand it to another service.

## GraphQL

- Mutations are `Mutations::<Resources>::<Action>`, resolvers `Resolvers::<Resource>Resolver` or `<Resources>Resolver`, types `Types::<Resources>::Object`, `CreateInput` and `UpdateInput`, registered in `app/graphql/types/mutation_type.rb` or `query_type.rb`. See `app/graphql/mutations/usage_attribution_types/create.rb`.
- They include `AuthenticableApiUser` and `RequiredOrganization` and declare `REQUIRED_PERMISSION` from `config/permissions.yml`. Older resolvers without a permission are not a model. The customer portal and admin ones use their own modules.
- A public mutation or query (no session) that checks a credential or a token counts its attempts with `Auth::AttemptsThrottle` (`ThrottlesAuthAttempts`) before any other work. The `invite` and `passwordReset` queries and the Google, Okta and Entra ID mutations do not yet: do not copy them.
- Return `result.success? ? result.record : result_error(result)`. Query logic lives in a query object.
- Load associations in types through `Sources::ActiveRecordAssociation`: `dataload_association` when a field returns the association as is, `dataloader.with(Sources::ActiveRecordAssociation, :name)` when it reads or reshapes it. Field nullability matches the model, except fields of the shared `Organization` type hidden from non-members, which are nullable.
- A secret field (`WebhookEndpoint.signingKeys`, `ApiKey.value`) is exposed only on the single-record query and on the mutations that create, update or rotate it, never on a list (`SanitizedApiKey`). `rotateApiKey` must return the new value. A type that other fields also reach uses an allow-list: those resolvers call `context.scoped_set!(:expose_<name>, true)`, and the field returns `nil` without it. Never hide it with a deny-list. `destroyApiKey` returning the value is not a model.

## Models and queries

- Read the model annotations and `db/structure.sql` before adding an index or writing a query: avoid duplicate indexes, and a composite index only serves its leftmost columns.
- `rubocop -A` reorders model macros unsafely: check the moved lines. The cops skip the `included do` blocks of concerns.
- Enums: values in a constant, then `enum :status, STATUSES, validate: true` (`validate: {allow_nil: true}` for a nullable column). New enums are PostgreSQL enums with string values (`{draft: "draft"}`); older ones use arrays on integer columns.
- Soft-deletable models use `Discard::Model` with `discard_column = :deleted_at` and `default_scope -> { kept }`, and are never hard deleted, except by `Organizations::PurgeService` when their organization is deleted. Discarding does not discard children: the service does it. Associations to a discardable parent use `-> { with_discarded }`.
- A bulk `update_all` that does not change the record as clients see it (a derived backfill, `search_terms`, a refresh flag) disables `Lago/UpdateAllUpdatedAt` inline with the reason. On `charges` and `charge_filters`, `updated_at` is a change signal (`RealtimeUsage.wallet_charge_changed_since?`, `RecurringAggregationSnapshots::FetchService`), so set it only for a real edit.
- Every list query has a deterministic order. `.first` and `.last` order by the UUID `id`, and `find_by` and `take` have no order. `find_each` raises in tests when the relation has an order.
- Query objects live in `app/queries` (`< BaseQuery`, `Filters = BaseFilters[...]`, `paginate` last). See `app/queries/contracts_query.rb`. Ransack attributes are listed in `ransackable_attributes`.
- Cursor pagination on a ClickHouse table goes through `CursorPagination::Keyset`, which binds the anchor time at microsecond precision. A hand-written keyset over a `DateTime64` column binds it through the adapter's `quoted_date` (`to_fs(:db)`), which truncates it to the whole second and drops the rows tied in that second.

## Code Review Rules

Read the PR description first, then check the code against it, against the rules of this file and against the topic files of what it touches.

- **Important** means it breaks behaviour, leaks data or blocks a rollback: a query not scoped to the organization, money as `Float` or rounded too early, a breaking change to the REST API, webhooks or GraphQL schema, a migration that locks a large table, a changed job signature. Naming and refactoring are nits at most.
- Do not report what CI enforces: RuboCop, `db/structure.sql`, `schema.graphql`, `schema.json`, model annotations.
- A claim about behaviour cites the `file:line` that shows it, not a guess from a method name.
- On a later review of the same PR, report only important findings on the new commits.

Also check:

- **Callers outside the diff.** Every caller of a changed method still gets what it expects: the return value, the default, the raised error.
- **Existing data.** The first run of the new code on rows written before it (defaults, `NULL`s, old enum values) works, or the PR adds a backfill or a guard.
- **Concurrency.** The same request sent twice, two writers on one record, a job running during the change. A uniqueness or ordering guarantee rests on a lock or a unique index, not on a check before the write.
- **Announced state.** For state that was sent outside (a webhook, a triggered alert, a balance shown), every event that changes its inputs has a path, both into and out of the state: configuration edits, deletion of the parent, time boundaries.
- **Errors.** A rescue catches the narrowest exception the code raises, and a spec covers it.
- **Tests.** Every new public method and branch has a spec, and the specs follow `docs/agents/specs.md`.
- **Cache keys.** When a cached value changes shape or meaning, its cache key changes in the same PR, and the PR says the cache is rebuilt once.
- **Large data.** A new or changed query on a table that grows with usage (events, fees, invoices, wallet transactions) has an index that serves it. Check the plan on a large dataset when unsure.
- **Sign-in and permissions.** A change to sign-in, tokens or permissions covers every sign-in path (password, Google, Okta, Entra ID) and both the REST and GraphQL APIs, and logs no email, token or request body.
- **Rules of this file.** A new violation of a rule of this file or a topic file is a finding, and so is a change that makes one wrong without updating it.
- **Self-contained diff.** The code does not reference a class, constant or column that neither the diff nor `main` has.

## Code style

- Fix RuboCop offenses in the files you change, and do not reformat other files.
- No `OpenStruct`: use `Struct`, `Data.define` or a hash.
- No guard clause right before the last line of a method: write an `if`/`else`.
- `?` methods return booleans, and datetime columns end with `_at`.
- Comments explain why, in one or two lines, with no ticket IDs, internal links or narration of the change.

## Commits and pull requests

- PRs are squash-merged: the PR title is the commit on `main`, in Conventional Commits (`type(scope): summary`, 72 characters or less; types `feat`, `fix`, `perf`, `refactor`, `chore`, `misc`, `docs`, `test`, `ci`, `build`, `revert`, `style`).
- The PR body follows `PULL_REQUEST_TEMPLATE.md` (`## Context`, `## Description`): why and what, no tour of the diff, updated when the approach changes. One concern per PR.
- A change visible outside this repo names the update it needs in the PR: [lago-openapi](https://github.com/getlago/lago-openapi) for a REST endpoint, parameter, field, error, limit or webhook payload; [lago-doc](https://github.com/getlago/lago-doc) for a behaviour users see, a new environment variable or setting, or an upgrade step for self-hosted users (`guide/migration`). An agent asks the user before preparing it, and never edits those repositories without that answer.
- A new environment variable has a safe default, and the PR names it with its default and purpose. A secret's name matches `Lago::Diagnostics::SECRET_PATTERN` (`_KEY`, `_SECRET`, `_TOKEN`, `_PASSWORD`), or the PR extends the masking of `lago:diagnostics`.

## Keeping this file current

- A review comment that points out a mistake no rule prevents, with a lesson beyond the PR, adds or fixes the rule in the same PR. A recurring pattern with no rule gets a proposed rule, with exact wording. One-off choices stay out.
- A rule a cop (`dev/cops`) or a spec can check goes there instead. A rule for one topic goes in its `docs/agents/` file. Tighten or replace a rule rather than stacking a new one, and remove rules that no longer match the code.
- Edit `AGENTS.md`. `CLAUDE.md` only imports it.
