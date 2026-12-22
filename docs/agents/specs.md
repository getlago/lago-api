# Specs

`AGENTS.md` applies too.

- `spec/` mirrors `app/`: a spec file is named after the class it tests, and its `RSpec.describe` names that class. Endpoint specs live in `spec/requests/api/v1` and `v2`. Billing scenarios in `spec/scenarios` go through API calls and jobs with `spec/support/scenarios_helper.rb`, rather than calling services.
- A bug fix comes with a spec that fails without the fix: run it once with the fix reverted to see it fail. Cover the negative case (a record that must not be returned) and the error paths.
- Before writing a spec, open one or two existing specs of the same kind (two `create_service_spec.rb` for a new create service) and follow their structure. Do not add top-level `describe` blocks they do not have.
- Test behaviour, not configuration: a spec for a threshold, a schedule or a webhook crosses the trigger and checks the side effect, not only the saved settings.
- A webhook or serializer spec compares the whole serialized object with `eq`, with an explicit value per field. The `creates webhook` shared example only checks the keys it is given, so a missing or renamed field still passes.
- An expected value computed by hand (proration, weighted sum, tiers) shows its derivation: write the arithmetic, or the literal with the arithmetic in a comment, and name where each term comes from (`eq((1000 + 7 + 20 * 18.fdiv(28)).ceil(5)) # snapshot + late event + 11 Feb event over 18 of 28 days`).
- A run counts only when its summary shows the expected number of examples and no "errors occurred outside of examples": a spec file that fails to load is left out of the count. Run new spec files on their own first. Running specs with pending migrations migrates the test database and rewrites `db/structure.sql` and the model annotations: revert that churn.
- Knapsack queue mode resets RSpec filters between batches. Mirror default tag exclusions in the CI runner arguments and manual-only file exclusions in both runners' file selection (`.github/workflows/spec.yml`).
- When a migration spec recreates a column or PostgreSQL type, reset the affected model's column information in an `after` hook so later examples do not reuse stale prepared statements.
- Helpers:
  - REST: `get_with_token(organization, path, params)` (also `post_`, `put_`, `delete_`), `json` for the parsed body, `expect(response).to be_not_found_error("alert")` (`be_v2_not_found_error` on a native v2 endpoint), `include_examples "requires API permission", "alert", "write"`.
  - GraphQL: `execute_graphql(current_user:, current_organization:, permissions:, query:, variables:)`, `it_behaves_like "requires current user"`, `"requires current organization"` and `"requires permission", "alerts:create"`.
  - Jobs: `have_enqueued_job`, `have_been_enqueued`, `have_enqueued_job_after_commit`. Never stub or spy on job classes (cop `Lago/NoExpectReceiveOnJob`).
  - Metadata: `:premium`, `clickhouse: true`, `transaction: false`, `cache: :memory`, `:sentry`, `:bullet` (fails on N+1 queries), `:billing_scale` (full-size billing scenarios, excluded by default; enable with `--tag billing_scale`), `v2_timestamps: false` (every spec under `spec/requests/api/v2` checks that its last JSON response renders datetimes to the microsecond; a spec of a v1 payload opts out).
  - Amounts: `LAGO_AMOUNT_SNAPSHOT=tmp/amounts.jsonl` makes each scenario example write the amounts of the invoices, fees, credits, taxes, credit notes and wallet transactions it created (`spec/support/amount_snapshot.rb`). The file is emptied at the start of the run, which is a single process with a fixed `--seed`. To compare two branches, run the base branch twice on the same day and ignore the examples whose lines differ between these two runs: for the others, a different line on the other branch means that an amount changed.
- A resolver or mutation spec has one shared example per check its class makes: `"requires current user"` for `AuthenticableApiUser`, `"requires current organization"` for `RequiredOrganization`, and `"requires permission"` with the full `REQUIRED_PERMISSION` list. When a class accepts several permissions, examples pass `permissions: described_class::REQUIRED_PERMISSION.sample`, so each run uses one of them.
- `aggregate_failures` is on by default, so several expectations in one example are fine.
- Name the subject: `subject(:result) { described_class.call(...) }`. Do not test `#initialize`.
- Declare fixtures with `let`, `let_it_be` or `before`, never inside `it`, and prefer `let` with `before` over `let!`. Stub with `allow` in `before`. Vary a scenario by overriding a `let` in a nested context, not by updating records in the example, unless that update is what the spec tests.
- Prefer `build` or `build_stubbed` when the test does not need the database. Build the target factory and let its associations create the rest. Entitlement factories are `:feature`, `:privilege` and `:entitlement`.
- Freeze time with `freeze_time` or `travel_to` instead of comparing with `be_within`. Compare lists with `eq`, or `match_array` when the order does not matter, instead of several `include` checks.
- Model specs use these blocks, in this order: `describe "enums"` and `"associations"` (one `it` each, with every association option), `"Clickhouse associations"` (`clickhouse: true`), `"Scopes"` (one `describe ".scope_name"` per scope), `"validations"` (one `it`, plus a nested `describe "<attribute> validation"` for a custom validation). PostgreSQL enums use `define_enum_for(:status).backed_by_column_of_type(:enum).validating.with_values(...)`. See `spec/models/x402/settlement_spec.rb`.

### TestProf

[TestProf](https://test-prof.evilmartians.io) helpers create shared records once per example group.

- Profile a category with `lago exec api ci/profile_specs.sh requests` (see [profiling specs](../profiling.md#profiling-specs)). Use FactoryProf to find association cascades and RSpecDissect to find repeated setup. Compare the same examples and seed before and after a change.
- In transactional specs, prefer `let_it_be` for persisted setup shared by several examples (organization, membership, customer, catalog records). Keep `let` for records whose inputs vary by example, depend on time travel or are rarely needed. A `let_it_be` block cannot read a `let`.
- `let_it_be` records are frozen (`spec/spec_helper.rb`). When a hook, example or the code under test updates one, add `refind: true` to that record only. For example, the product catalog and API permission hooks update the organization. `refind` loads a fresh copy per example; `reload: true` reloads the shared instance in place.
- Use `before_all` for setup that only needs to exist, such as `before_all { create_default(:billable_metric) }`.
- `create_default(:organization)` makes factories reuse that organization. A record of another organization needs it passed explicitly (`create(:invoice, organization: create(:organization))`), and a `let_it_be` is declared after the records it depends on.
- `transaction: false` groups delete all rows after each example, which removes `let_it_be` and `before_all` records: use `let` there. A group whose examples run threads also needs no `let_it_be` or `before_all` in an outer group: `before_all` makes every thread share one connection (`lock_thread`), so the threads wait on each other in Ruby and the example hangs past its `Timeout`.
