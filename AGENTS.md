# AGENTS.md

Rails backend of [Lago](https://github.com/getlago/lago). PostgreSQL and Redis are required; ClickHouse, Kafka and a premium license are optional, so code must also work without them.

This repository is public. Code, comments, specs, commits and PRs must not contain customer data, secrets or internal URLs, and ticket IDs stay out of code and comments.

## Commands

The app runs with Docker Compose from [getlago/lago](https://github.com/getlago/lago), where `lago` is an alias for `docker compose -f docker-compose.dev.yml` (see its `docs/dev_environment.md`). Run commands in the `api` service. Specs use the `lago_test` database through `DATABASE_TEST_URL`, which only the `api` service sets. In a worker container the test environment falls back to `DATABASE_URL`, the development database `lago`, and the suite empties it.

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

- The specs that cover it pass, and only those run (see "Specs" for what counts as a passing run). CI runs the full suite, lints the changed `.rb` files and runs `bin/rails zeitwerk:check`.
- `rubocop -a` passes on the changed files.
- The generated files below are regenerated.
- A convention the change adds, or a rule of this file it makes wrong, is updated here in the same PR.

Running commands:

- The container mounts the main checkout at `/app`. For a git worktree inside it, add `-w /app/<worktree path>` after `exec`. The worktree also needs the gitignored `.env`, `config/master.key` and `config/keys` of the main checkout: link them with relative symlinks so they resolve inside the container (`config/keys` sits one level deeper than `.env`, so its target has one more `../`). Create the symlinks from the container: one created or changed on the host can keep its old target inside it. Worktrees share the databases of the main checkout, so check `bin/rails db:migrate:status` before migrating: migrations applied from other branches end up in the `db/structure.sql` dump. When the worktree's `Gemfile.lock` differs from the main checkout's, run `bundle install` from the worktree first: the container's gems follow the main checkout.
- Specs run from a worktree take `LAGO_DISABLE_SCHEMA_DUMP=true ANNOTATERB_SKIP_ON_DB_TASKS=true`. When the branch's schema differs from `lago_test`, the suite reloads the test database, and without these variables it also rewrites `db/structure.sql` and the model annotations of the worktree. When another run holds `lago_test` (lock waits in `pg_stat_activity`), point `DATABASE_TEST_URL` at a throwaway `lago_test_<name>` database, prepare it with `RAILS_ENV=test bin/rails db:create:primary db:schema:load:primary`, run the specs, then `RAILS_ENV=test bin/rails db:drop:primary`. Load the schema without `LAGO_DISABLE_SCHEMA_DUMP`: the test config reads `schema_dump` for the load too, so the variable turns the load into a no-op.
- Without Docker, the same commands run without the `lago exec api` prefix. `config/environments/test.rb` loads `.env`, whose template `.env.dist` points `DATABASE_URL` at a local `lago_test` database. Redis must be reachable too, and ClickHouse for `clickhouse: true` specs; `.github/workflows/spec.yml` shows the other variables and the RSA keys the suite needs.

### Generated files

CI fails when these files are stale, so regenerate and commit them with the change that causes them:

- `db/structure.sql` and the schema annotations at the bottom of models, after a migration (`db:migrate` updates both in development). CI also runs every migration on an empty database.
- `schema.graphql` and `schema.json`, after any GraphQL change. This includes a new permission, enum value or webhook type.
- `config/locales/**/*.yml`, edited by hand, then normalized with `i18n-tasks normalize`.

Never edit the schema files or annotations by hand. Revert changes that do not come from your change, such as annotation churn or a `db/structure.sql` dumped from a local or test database. Running specs with pending migrations migrates the test database and rewrites both.

## Ground rules

- **Tenancy.** Load tenant data through its organization: `current_organization.customers.find_by(...)` or `Model.where(organization:)`. Every new table has a `NOT NULL` `organization_id` with a foreign key, not an organization reached `through:` another table. `spec/organization_id_column_spec.rb` fails when the column is missing (it does not check `NOT NULL` or the foreign key). Its skip list holds only authentication data written before any organization exists (users, password resets, user devices, pending signups) and tables older than the rule: add a table there only for that reason, with a comment saying so.
- **Money.** Amounts are integer `*_amount_cents` columns next to a currency. Keep unrounded values as `BigDecimal` (`precise_*_amount_cents`) and round once, at the end. Never use `Float` for money.
- **Dates.** Billing dates follow the customer timezone (`customer.applicable_timezone`, `*_in_customer_timezone` helpers), not `Time.zone`, UTC or a bare `.to_date`. Billing periods come from `Subscriptions::DatesService`.
- **Contract billing.** `ContractRateCard.next_billing_at` holds the next periodic obligation. `Billing::BillableSegment.billing_at` is that obligation's instant; pricing adapters derive the terms' anchor from the coverage and billing terms. Billing output, its completed `BillingOperation` and cursor advancement commit together under the customer billing-schedule lock. Contract drafts refresh only from linked operations; missing links fail before fees are reset. Contract activation persists its initial periodic operation. Rate changes on fixed-advance cards persist `reconcile_advance_coverage` operations, but their processing is deferred. Termination replans the cursor to the final obligation without skipping overdue coverage.
- **Contract wallets.** A contract wallet's `balance_cents` and an entry's `remaining_credit_amount_cents` change only in `CatalogWallets::Ledger::*`, under `Customers::LockService` (`:catalog_wallet`). A caller that picks entries by what they have left holds that lock around the pick and the debit. Locks are taken in this order: the billing-schedule lock, the contract row, the `:catalog_wallet` lock, the wallet row, its entries.
- **Compatibility.** SDKs, lago-front and customers rely on the REST API, the webhook payloads and the GraphQL schema. Add optional fields and parameters; do not rename or remove existing ones.
- **Breaking changes.** Before rejecting input that the API accepts today (a new validation, a tighter limit, a stricter format), check how production requests and data use it, not only the code and the docs. When the input is in use, keep accepting it (for example by falling back to the previous behaviour) or put the change behind a setting, and say in the pull request what was checked.
- **Rolling deploys.** Jobs enqueued by the previous version run on the new one, so a renamed job class or a changed `perform` signature must keep accepting old jobs for one release. A new validation must accept existing rows (`validates :email, ..., if: :email_changed?`).
- **Ruby version.** [getlago/lago](https://github.com/getlago/lago) builds this app for its single-container image on the lago-packages bases pinned by digest in `docker/Dockerfile` (`API_BUILD_IMAGE`, `RUNTIME_IMAGE`). A change to `.ruby-version` or the `Gemfile` `ruby` requirement needs those pins moved to a base that ships that Ruby, or that image stops building.
- **Input.** Cast and validate input before using it (`ActiveModel::Type::Boolean.new.cast`, enum values). Bad input returns a validation error, never a 500. Never interpolate input into SQL: use bind parameters or `connection.quote`.
- **Feature gating.** Premium features check `License.premium?`. Premium integrations check `organization.<integration>_enabled?` (`Organization::PREMIUM_INTEGRATIONS`), which includes the license check. A rollout flag is declared in `app/config/feature_flags.yaml`, with a description and owners, and read with `organization.feature_flag_enabled?(:name)`. Cloud self-serve (signup with email verification, sandboxes) is gated by the deployment variable `LAGO_SELF_SERVE_ENABLED`, read only through `Lago::SelfServe.enabled?` and checked at boot by `Lago::SelfServe.validate!`. Its GraphQL entry points include `RequiresSelfServe` (`self_serve_disabled` when off); those that check a signup email, create a pending signup, send a signup email, or create a user or an organization include `RequiresSelfServeSignup` instead, which also answers `signup_disabled` when `LAGO_DISABLE_SIGNUP` is on. A self-serve production organization waiting for a payment method (`Organization#awaiting_payment_method?`) is refused with `organization_inactive` by `RequiredOrganization` (GraphQL) and `Api::BaseController` (REST), while its sandbox stays open: a new org-scoped entry point goes through one of them, and reads the status through that method, never the column. The REST gate trusts the API key cache, so `activation_status` changes only through a lago-api service that calls `ApiKeys::CacheService.expire_all_cache(organization)` in an `after_commit {}` block of its transaction, never a model callback; no other system writes the column. Only signup creates a pending organization, and only while `LAGO_SELF_SERVE_REQUIRE_PAYMENT_METHOD` is on, read through `Lago::SelfServe.require_payment_method?` and refused at boot without self-serve or the activation key.
- **Billing engine migrations.** A `BillingEngineMigration` links a V1 organization to the shadow organization that mirrors it. Code that asks whether an organization is migrated or shadow reads `BillingEngineMigrations::Lookup` (`for_source`, `for_shadow`, `shadow_organization?`), a per-process snapshot refreshed every minute, never the table: it runs on hot paths for every organization. A shadow organization sends nothing out: a service that creates or updates a webhook endpoint, an outbound integration, a payment provider or a setting that emails or calls a third party includes `BillingEngineMigrations::ShadowOutboundGuard` and returns `shadow_outbound_failure` when `shadow_outbound_refused?`.
- **Scope.** Keep the diff to the task, and look for an existing helper before writing a new one. A bug fix also covers its sibling paths: REST and GraphQL, create and update services, the PostgreSQL and ClickHouse event stores.

## Sandbox organizations

A production organization can have one sandbox (`sandbox_organization`), where its users test billing without touching production. `Organization#sandbox?` tells them apart.

- **Creation.** A sandbox is created with its production by `Organizations::CreateSelfServeService`, or an existing organization is linked to it by `Organizations::LinkSandboxService`, which refuses a target with anything the mirrors below would not overwrite.
- **Locking.** A write that changes an organization's members, roles, login methods or premium settings locks it with `Organizations::SandboxLockService` in its transaction before it reads what it checks: the organization first, then its sandbox, never the reverse, and `sandbox?` is read only after the lock.
- **Mirrors.** The sandbox mirrors its production's members, roles and custom role definitions: a write path for them changes production, then calls `Memberships::SyncSandboxService` or `Roles::SyncSandboxService` in the same transaction, and refuses a sandbox with `forbidden_failure!(code: "sandbox_managed_by_production")`. It also mirrors premium integrations, feature flags and authentication methods through `Organizations::SyncSandboxSettingsService`, called in the transaction of each production change, and trusts the SSO sessions of its production.
- **Copy to production.** Copy to production copies one sandbox item into its production (`CopyToProduction::CopyService`), matching items by code and never changing an existing one. An item type is a `CopyToProduction::Items::<Name>Item` registered in `CopyToProduction::Items::TYPES`, which feeds the GraphQL enum: it finds its sandbox source and its kept production twin, lists its dependencies, parent and children (copied after it, as a category's products), answers in `refusal` only what the copy refuses beyond its create service, and creates through that service with `call!`, so a refusal rolls the whole copy back; a type that is a resource of the activity log adds a `<item>.copied_to_production` activity type, and the others return nil from `activity_type`. Side effects of a create service go in `after_commit`, as the copy runs it inside its own transaction. A type listed in `Items::INTERNAL_TYPES` is only copied along with another item, and is left out of the GraphQL enum.
- **Protections.** What a sandbox produces must not pass for production. Every PDF renders through `Utils::PdfGenerator`, which adds a TEST watermark to the documents of a sandbox and refuses a document without an organization: a new document type adds its notice to `SANDBOX_NOTICES`.

## Services

Business logic, and every create, update or delete of a model, lives in a service in `app/services`, except one-off scripts (see "Migrations"). Model a new one on `app/services/x402/connections/create_service.rb`.

- Name it `<Namespace>::<Action>Service`, such as `Customers::CreateService`.
- It inherits `BaseService`, stores its keyword arguments in instance variables with private `attr_reader`s, then calls `super`. Its only public method is `call`, without arguments (cop `Lago/ServiceCall`), and it returns `result`.
- Declare the result: `Result = BaseResult[:customer, :subscription]`, or `Result = BaseResult` when nothing is returned.
- Callers use `Service.call(...)`, or `Service.call!(...)` to raise `BaseService::FailedResult` on failure. Never `Service.new(...).call`: it skips the middlewares (activity log, tracing).
- Fail early with `return result.not_found_failure!(resource: "customer")`. User errors use `single_validation_failure!(field:, error_code:)`, `validation_failure!(errors:)`, `record_validation_failure!(record:)`, `forbidden_failure!(code:)` when the license, the plan, the caller's rights or a record's state refuse the action (pass the code; it defaults to `feature_unavailable`). `not_allowed_failure!(code:)` stays for its existing callers only: new code does not use it. `gone_failure!(code:)` (`410`, it can no longer be done) and `conflict_failure!(code:)` (`409`, another operation holds it) render in v1 only: v2 and GraphQL raise on them. Error codes are snake_case tokens (`value_is_invalid`) that the front-end translates, not sentences. A service whose codes are already sentences that v1 and GraphQL clients read keeps them, and passes the tokens native v2 renders in their place: `validation_failure!(errors:, codes: {to: ["invalid_email_format"]})`. A validation error can carry meta, facts per field that let a client fix its next request, each key declared with its JSON type in `ValidationMeta::KEYS` and rendered by native v2 only: `single_validation_failure!(field: :position, error_code: "...", meta: {min: 1, max: 3})`, or `validation_failure!(errors:, meta: {position: {min: 1, max: 3}})`. `record_validation_failure!` derives from each error the one bound its value crossed: `min` or `max` from an inclusive Integer bound of a numericality validator, `min_length` or `max_length` from the `minimum` or `maximum` of a length validator on a String. Rename its fields with a block, `record_validation_failure!(record:) { (it == :images) ? :image : it }`, or `ValidationFailure#remap`, not by re-keying `messages`, which drops the meta.
- `service_failure!` and unknown failures become a 500 in REST and GraphQL. Keep them for real server errors.
- Never drop the failure of an inner service: check `success?` and pass it on with `result.fail_with_error!(inner_result.error)`, or use `call!`.
- Inside a transaction, enqueue jobs with `SomeJob.perform_after_commit(...)` or an `after_commit {}` block. A plain `perform_later` can run before the commit and miss the data.
- Roll back by raising. `ActiveRecord::Rollback` is ignored when an outer transaction exists.
- Serialize concurrent work on a customer with `Customers::LockService`, inside a transaction. A lock not built on `BaseLockService` polls with the query cache off and clears it once held: the executor caches reads for the whole request or job, so a check repeated under the lock would read the answer from before it.
- A uniqueness validation checks before writing, so a concurrent request can pass it and hit the unique index. Rescue `ActiveRecord::RecordNotUnique` with `unique_index_failure!(e, "<index name>" => :field)`, which answers `value_already_exist` as the validation does and raises any other violation (`violated_unique_index(e)` gives the index name).
- `Webhooks::*` services, `CacheService` subclasses and the payment provider services built on `TypedResults` follow their own base classes. Do not use them as a model for other services.

## Jobs

- A job that runs one service has its name with `Job` (`Contracts::ActivateService` runs in `Contracts::ActivateJob`), takes positional arguments (records or ids) and calls `Service.call!`. See `app/jobs/contracts/activate_job.rb`.
- `ApplicationJob` sets Sidekiq `retry: 0`. Retries only come from `retry_on` (lock errors, `LagoHttpClient::HttpError`, `BaseService::ThrottlingError`) or an explicit `sidekiq_options retry:`; any other error sends the job to the dead set.
- Use an existing queue. Dedicated queues are enabled by a `SIDEKIQ_<NAME>` flag and fall back to a queue the default worker reads (`config/sidekiq/*.yml`). A new queue needs a Sidekiq config, a start script in `scripts/` and its own `SIDEKIQ_<NAME>` flag.
- Jobs must be idempotent. A retry must also resume committed-but-unfinished work (such as a generating invoice), even when the original operation is no longer pending. Add `unique` (usually `:until_executed, on_conflict: :log`) when the same job can be enqueued twice. Enqueue many jobs with `ApplicationJob.perform_all_later`, which raises for unique jobs.
- A new webhook `resource.action` needs a `Webhooks::<Resources>::<Action>Service` (see `app/services/webhooks/customers/created_service.rb`), an entry in `SendWebhookJob::WEBHOOK_SERVICES` and one in `config/webhook_event_types.yml`, then a GraphQL schema dump. It is sent with `SendWebhookJob.perform_after_commit("resource.action", record)`.

## REST API

- Controllers inherit `Api::V1::BaseController` (`Api::V2::BaseController` for a native v2 one), load records through `current_organization` and call a service. See `app/controllers/api/v1/usage_attribution_types_controller.rb`.
- Every controller has a `resource_name`, an entry of `ApiKey::RESOURCES`. Without it, every API key of an organization with the `api_permissions` premium integration gets a 403, and only the `"requires API permission"` shared example catches it.
- Look records up with `find_by` and answer `not_found_error(resource: "alert")`. `find` gives a generic error code.
- Render failures with `render_error_response(result)`, records with `::V1::<Model>Serializer`, and lists with `::CollectionSerializer` and `pagination_metadata`. `create` returns 200, not 201.
- Shared routes go in `config/routes/shared_api.rb`, which is also served under `/api/v2` as beta. Native v2 routes are declared first in `config/routes.rb`. Unknown invoice, credit-note and billable-metric v2 routes return 404 rather than falling through to v1. Their controllers (`app/controllers/api/v2`) include customers, billing entities, the product catalog, taxes, contracts and what they bill (catalog invoices, product fees), plus credit notes: cursor pagination filtered on `created_at_from` and `created_at_to` (`date_range_filtered_index(:created_at)` then `date_range_filters` in the controller, `with_date_range` in the query, specced with the `"a v2 list filtered on created_at"` shared example; the logs filter on `from_date` and `to_date`), `app/serializers/v2`, no nested resources in lists, and a `deleted_at` on every soft-deletable record (`null` until it is deleted). Each one declares `serializable_with ::V2::<Model>Serializer` (metadata-only controllers reuse `::V1::MetadataSerializer`; `root:` when the JSON key is not the singular controller name, `expand_on:` for actions other than `show`) and renders with the generated `render_<root>(record)` and `render_<root plural>(relation)` (use `render_resource(record)` for an uncountable root such as metadata, whose generated names collide), never with a serializer, a `CollectionSerializer` or a `CursorPagination::Page` built by hand. Invoices `void` renders a v1 invoice; credit-note `estimate` uses a separate estimated-note root and serializer. A record embeds a related one only on `expands[]=<name>`, one level deep: its serializer declares `expandable :name, serializer:`, which adds `model.<name>`, or what the serializer's own private method `<name>` returns, at the end of `serialize`. See `app/controllers/api/v2/products_controller.rb`. A webhook cannot ask for expansions: `Webhooks::BaseService` renders its body through `for_webhook!`, which embeds the ones declared with `webhooks: true` unless the service built its serializer with `webhook: false`, and refuses an expansion in `includes:` either way. A serializer that renders a record inside its own webhook body passes `webhook: true` itself. The activity log of a catalog invoice logs the same body. A product catalog record sent under a v1 event name (catalog plans, invoices, credit notes, wallet alerts) renders its V2 serializer, chosen by record in the webhook service, never a v1 body padded with null keys. Do not add counts of related records to v2 payloads: a client counts the related list, with `include_total_count` when it is cursor paginated. Webhooks keep the counts they already send: `plan.*` passes the internal `:counts` include of `V2::CatalogPlanSerializer`. A serializer declares its datetimes with `timestamps :created_at, :updated_at, :deleted_at` (cop `Lago/V2TimestampFormat`), which renders `model.<name>`, or what the serializer's own private method `<name>` returns, with `format_time`; its dates render with `format_date`. The generated render methods pass the internal `:usec_timestamps` include, which `format_time` reads to render datetimes to the microsecond: webhooks and activity logs render the same serializers without it, at whole seconds.
- Native v2 errors are `{code, details}`, with the status in the HTTP response only: `details` is always an array of `{code, field, meta}`, one entry per code in the order of the failure, and `meta` is always an object. A code that is not a snake_case token, such as a sentence of Rails, renders as `value_is_invalid` and is reported. `field` is a path into the request: keys joined by dots, and `[n]` for the n-th element of a list, from 0 (`rates[1].rate_properties.amount`), with `base` for the request as a whole. A service that renames the errors of a list element builds the path with `ValidationFailure.item_field(:rates, index, field)`, which gives `rates[1]` for its `base`. A 404 is `resource_not_found` with the resource in `meta` (only the plan entitlements replace and merge and the contract entitlements update answer an unknown feature or privilege code of their body with a 422 `resource_not_found` on `entitlements.<feature>[.<privilege>]`, through `Api::EntitlementsErrors`; other writes keep the 404), a `not_allowed_failure!` is a 422, and a filter that a query's contract refuses (`BaseQuery::FiltersFailure`) a 422 `value_is_invalid` on the filter. `Api::V2::BaseController` includes `Api::V2Errors`, which defines under the same names the `Api::V1Errors` renderers that callbacks shared with v1 call, and overrides `ApiResponses#not_found_error`, while `Api::V1Errors` is included by `Api::V1::BaseController`; `native_controllers_spec` lists the v1-only renderers and fails on one added later until it is classified. So call `render_error_response`, `not_found_error`, `forbidden_error` or `validation_errors` as in v1, and `invalid_request_error(code:, error_details: {param => {reason:, **meta}})` for a 400. Never render an error body by hand, and never change `Api::V1Errors` for v2: v1, Admin and the data API share it. A provider failure is a `provider_error` that names its provider in `meta` (`provider_name`), and the provider's error code when it gives one (`provider_error_code`), never its message. `meta`, from the failure or the 400 `error_details`, goes through `ValidationMeta.check`: a key keeps one meaning and one JSON type across codes (`min` and `max` bound a value, `min_length` and `max_length` a length, `max_items` a number of elements, all inclusive integers) and is added, never renamed. Only a 400 echoes what the request sent (`value`, `invalid_values`).
- Mask secret parameters in API logs with `filter_audit_log_params!` and secrets in the response body with `filter_audit_log_response!` (exact key name, any depth, replaced by "[FILTERED]").
- The admin REST namespace (`app/controllers/admin`, `X-Admin-API-Key` against `ADMIN_API_KEY`) is drawn only in local environments. The one exception is `POST /admin/organizations/:id/activate`, which billing-accounts calls on the internal ingress: it is drawn only when self-serve is on and `LAGO_ADMIN_API_BILLING_ACCOUNTS_KEY` is set, and takes that key as a Bearer token, compared in constant time, never `ADMIN_API_KEY`. `ADMIN_API_KEY` can add any user to any organization: never hand it to another service.

## GraphQL

- Mutations are `Mutations::<Resources>::<Action>`, resolvers `Resolvers::<Resource>Resolver` or `<Resources>Resolver`, types `Types::<Resources>::Object`, `CreateInput` and `UpdateInput`. Register them in `app/graphql/types/mutation_type.rb` or `query_type.rb`. See `app/graphql/mutations/usage_attribution_types/create.rb` and `app/graphql/resolvers/usage_attribution_types_resolver.rb`.
- Mutations and resolvers of the app include `AuthenticableApiUser` and `RequiredOrganization` and declare `REQUIRED_PERMISSION`, defined in `config/permissions.yml`. Some older resolvers have no permission: do not copy them. The customer portal and admin ones use their own modules, and `createSelfServeOrganization` (signup Step 3), whose user has no organization yet, includes `AuthenticableApiUser` and `RequiresSelfServeSignup` only, and no signup guard: the session already limits it.
- A public mutation or query (no session) that checks a credential or a token counts its attempts with `Auth::AttemptsThrottle` (`ThrottlesAuthAttempts`) before any other work. The `invite` and `passwordReset` queries, the Google login, register and invite mutations, and the Okta and Entra ID ones do not yet: do not copy them. The self-serve signup ones call `GuardsSignupAttempts#signup_guard_error` right after the self-serve gate, before any password hashing, email, provider call or write; its `GUARDS` table holds their rules and reCAPTCHA action, so they declare no rule or action of their own.
- Return `result.success? ? result.record : result_error(result)`. Keep query logic in a query object, not in the resolver.
- Avoid N+1 queries with `dataload_association` in types. Match field nullability to the model, except a field of the shared `Organization` type that is hidden from non-members: it is nullable and answers null to them.
- A secret field (`WebhookEndpoint.signingKeys`, `ApiKey.value`) is exposed on the single-record query and on the mutations that create, update or rotate it (`rotateApiKey` must return the new value), never on a list. `destroyApiKey` also returns the full value: do not copy it. Lists use a separate sanitized type (`SanitizedApiKey`); a type that other fields also reach uses an allow-list instead: those resolvers call `context.scoped_set!(:expose_<name>, true)`, and the field returns `nil` unless that flag is set. Never hide it with a deny-list.

## Models and queries

- Model schema annotations are generated. Read them and `db/structure.sql` before adding an index or writing a query: avoid duplicate indexes, and remember that a composite index only serves its leftmost columns.
- Declarative class-level macros stay at the top of the model, before any method, in the order of `Layout/ClassStructure` in `.rubocop.yml`. Settings such as `self.table_name =` come right after the includes and the constants (cop `Lago/ModelSettingsAfterConstants`). `rubocop -A` fixes the order, but the fix is unsafe: check the moved lines. The cops do not check the `included do` blocks of concerns.
- Declare enum values in a constant, then `enum :status, STATUSES, validate: true` (`validate: {allow_nil: true}` for a nullable column). New enums are PostgreSQL enums with string values: `STATUSES = {draft: "draft", active: "active"}.freeze`. Older enums use arrays on integer columns.
- Soft-deletable models use `include Discard::Model` and are never hard deleted. They set `self.discard_column = :deleted_at` and `default_scope -> { kept }`. Bulk deletion is `update_all(deleted_at: Time.current, updated_at: Time.current)` (cop `Lago/DiscardAll`). Discarding a record does not discard its children (`dependent:` does not apply), so the service discards them explicitly. Associations to a parent that can be discarded use `-> { with_discarded }`.
- `update_all` skips callbacks, so a bulk write sets `updated_at` itself (cop `Lago/UpdateAllUpdatedAt`), unless the record as clients see it does not change: a backfill of a value derived from the row, an internal derived column such as `search_terms`, or a refresh flag that a job clears with the real change. Those calls disable the cop inline with the reason. On `charges` and `charge_filters`, `updated_at` is read as a change signal (`RealtimeUsage.wallet_charge_changed_since?`, the watermark of `RecurringAggregationSnapshots::FetchService`), so a bulk write there sets it only for a real edit.
- Give every list query a deterministic order. `.first` and `.last` order by the UUID `id`, not by creation, and `find_by` and `take` have no order: add an explicit order whenever the record picked matters. `find_each` iterates by id, and raises in tests when the relation has an order.
- Query objects live in `app/queries` (`< BaseQuery`, `Filters = BaseFilters[...]`, `paginate` last). See `app/queries/contracts_query.rb`. Ransack attributes must be listed in `ransackable_attributes`.

## Migrations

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
- ClickHouse DDL is not transactional: one DDL change per migration, explicit `up` and `down`, `IF NOT EXISTS` and `IF EXISTS` guards.
- Kafka engine tables cannot be altered: drop and recreate the queue table and its materialized view.

## Specs

- `spec/` mirrors `app/`: a spec file is named after the class it tests, and its `RSpec.describe` names that class. Endpoint specs live in `spec/requests/api/v1` and `v2`. Billing scenarios in `spec/scenarios` go through API calls and jobs with `spec/support/scenarios_helper.rb`, rather than calling services.
- A bug fix comes with a spec that fails without the fix: run it once with the fix reverted to see it fail. Cover the negative case (a record that must not be returned) and the error paths.
- Before writing a spec, open one or two existing specs of the same kind (two `create_service_spec.rb` for a new create service) and follow their structure. Do not add top-level `describe` blocks they do not have.
- Test behaviour, not configuration: a spec for a threshold, a schedule or a webhook crosses the trigger and checks the side effect, not only the saved settings.
- A webhook or serializer spec compares the whole serialized object with `eq`, with an explicit value per field. The `creates webhook` shared example only checks the keys it is given, so a missing or renamed field still passes.
- An expected value computed by hand (proration, weighted sum, tiers) shows its derivation: write the arithmetic, or the literal with the arithmetic in a comment, and name where each term comes from (`eq((1000 + 7 + 20 * 18.fdiv(28)).ceil(5)) # snapshot + late event + 11 Feb event over 18 of 28 days`).
- A run counts only when its summary shows the expected number of examples and no "errors occurred outside of examples": a spec file that fails to load is left out of the count. Run new spec files on their own first.
- When a migration spec recreates a column or PostgreSQL type, reset the affected model's column information in an `after` hook so later examples do not reuse stale prepared statements.
- Helpers:
  - REST: `get_with_token(organization, path, params)` (also `post_`, `put_`, `delete_`), `json` for the parsed body, `expect(response).to be_not_found_error("alert")` (`be_v2_not_found_error` on a native v2 endpoint), `include_examples "requires API permission", "alert", "write"`.
  - GraphQL: `execute_graphql(current_user:, current_organization:, permissions:, query:, variables:)`, `it_behaves_like "requires current user"`, `"requires current organization"` and `"requires permission", "alerts:create"`.
  - Jobs: `have_enqueued_job`, `have_been_enqueued`, `have_enqueued_job_after_commit`. Never stub or spy on job classes (cop `Lago/NoExpectReceiveOnJob`).
  - Metadata: `:premium`, `clickhouse: true`, `transaction: false`, `cache: :memory`, `:sentry`, `:bullet` (fails on N+1 queries), `v2_timestamps: false` (every spec under `spec/requests/api/v2` checks that its last JSON response renders datetimes to the microsecond; a spec of a v1 payload opts out).
- A resolver or mutation spec has one shared example per check its class makes: `"requires current user"` for `AuthenticableApiUser`, `"requires current organization"` for `RequiredOrganization`, and `"requires permission"` with the full `REQUIRED_PERMISSION` list. When a class accepts several permissions, examples pass `permissions: described_class::REQUIRED_PERMISSION.sample`, so each run uses one of them.
- `aggregate_failures` is on by default, so several expectations in one example are fine.
- Name the subject: `subject(:result) { described_class.call(...) }`. Do not test `#initialize`.
- Declare fixtures with `let`, `let_it_be` or `before`, never inside `it`, and prefer `let` with `before` over `let!`. Stub with `allow` in `before`. Vary a scenario by overriding a `let` in a nested context, not by updating records in the example, unless that update is what the spec tests.
- Prefer `build` or `build_stubbed` when the test does not need the database. Build the target factory and let its associations create the rest. Entitlement factories are `:feature`, `:privilege` and `:entitlement`.
- Freeze time with `freeze_time` or `travel_to` instead of comparing with `be_within`. Compare lists with `eq`, or `match_array` when the order does not matter, instead of several `include` checks.
- Model specs use these blocks, in this order: `describe "enums"` and `"associations"` (one `it` each, with every association option), `"Clickhouse associations"` (`clickhouse: true`), `"Scopes"` (one `describe ".scope_name"` per scope), `"validations"` (one `it`, plus a nested `describe "<attribute> validation"` for a custom validation). PostgreSQL enums use `define_enum_for(:status).backed_by_column_of_type(:enum).validating.with_values(...)`. See `spec/models/x402/settlement_spec.rb`.

### TestProf

[TestProf](https://test-prof.evilmartians.io) helpers create shared records once per example group.

- Use `let_it_be` for records that examples read and do not change (organization, customer, plan, billable metric). A `let_it_be` block cannot read a `let`.
- `let_it_be` records are frozen (`spec/spec_helper.rb`). When an example or the code under test updates one, add `refind: true` to that record only. It loads a fresh copy before each example, while `reload: true` reloads the shared instance in place.
- Use `before_all` for setup that only needs to exist, such as `before_all { create_default(:billable_metric) }`.
- `create_default(:organization)` makes factories reuse that organization. A record of another organization needs it passed explicitly (`create(:invoice, organization: create(:organization))`), and a `let_it_be` is declared after the records it depends on.
- `transaction: false` groups delete all rows after each example, which removes `let_it_be` and `before_all` records: use `let` there. A group whose examples run threads also needs no `let_it_be` or `before_all` in an outer group: `before_all` makes every thread share one connection (`lock_thread`), so the threads wait on each other in Ruby and the example hangs past its `Timeout`.

## Code Review Rules

Read the PR description first, then check the code against it and against the ground rules above.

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
- **Tests.** Every new public method and branch has a spec, and the specs follow the rules above.
- **Cache keys.** When a cached value changes shape or meaning, its cache key changes in the same PR, and the PR says the cache is rebuilt once.
- **Large data.** A new or changed query on a table that grows with usage (events, fees, invoices, wallet transactions) has an index that serves it. Check the plan on a large dataset when unsure.
- **Sign-in and permissions.** A change to sign-in, tokens or permissions covers every sign-in path (password, Google, Okta, Entra ID) and both the REST and GraphQL APIs, and logs no email, token or request body.
- **Rules of this file.** A new violation of a rule here is a finding, and so is a change that makes a rule here wrong without updating it.
- **Self-contained diff.** The code does not reference a class, constant or column that neither the diff nor `main` has.

## Code style

- RuboCop (Standard, plugins and the custom cops in `dev/cops`) defines the style. Fix offenses in the files you change, and do not reformat other files.
- No `OpenStruct`: use `Struct`, `Data.define` or a hash.
- No guard clause right before the last line of a method (`return other unless condition` then `value`): write an `if`/`else` instead.
- `?` methods return booleans, and datetime columns end with `_at`.
- Comments explain why, in one or two lines. No ticket IDs, internal links or narration of the change.

## Commits and pull requests

- PRs are squash-merged, so the PR title becomes the commit on `main`. It follows Conventional Commits, `type(scope): summary`, in 72 characters or less. Types: `feat`, `fix`, `perf`, `refactor`, `chore`, `misc`, `docs`, `test`, `ci`, `build`, `revert`, `style`.
- The PR body follows `PULL_REQUEST_TEMPLATE.md` (`## Context`, `## Description`). It says why the change is needed and what it changes, without a tour of the diff, and it is updated when the approach changes.
- One concern per PR. An `AGENTS.md` rule that comes from the PR's own review is part of it.
- A change visible outside this repo also needs an update elsewhere, and the PR description says which:
  - [lago-openapi](https://github.com/getlago/lago-openapi) for a REST endpoint, parameter, field, error, limit or webhook payload.
  - [lago-doc](https://github.com/getlago/lago-doc) for a behaviour users see, a new environment variable or setting, or a step self-hosted users must take when upgrading (a page under `guide/migration`).
- When a change needs one of these updates, an agent says so and asks the user whether to prepare it. It never edits those repositories without that answer.

## Environment variables

- A new environment variable is read with a safe default, and the PR description names it with its default and purpose, so the self-hosting docs and the deployment configs can follow.
- `lago:diagnostics` prints every environment variable for support tickets and masks values by name (`Lago::Diagnostics::SECRET_PATTERN`). A variable that holds a secret has a name the pattern matches (`_KEY`, `_SECRET`, `_TOKEN`, `_PASSWORD`). If it cannot, for example a URL with a key in its path, the PR extends the masking.

## Keeping this file current

- When a review comment points out a mistake that no rule here prevents, and the lesson applies beyond this PR, the same PR adds or fixes the rule in this file. One-off choices and personal preferences stay out.
- When you notice a recurring pattern in the code, or a repeated step in the workflow, that no rule here captures, propose adding it rather than leaving it undocumented. Suggest the exact wording so a maintainer can approve it.
- A rule that a cop (`dev/cops`) or a spec can check goes there instead. Keep this file short: tighten or replace an existing rule rather than stacking a new one, and remove rules that no longer match the code.
- Edit `AGENTS.md`. `CLAUDE.md` only imports it.
