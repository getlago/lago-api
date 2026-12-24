# Declarative scenarios

A YAML file under `spec/scenarios` describes the organization, the resources, the steps and the expected values of one example. `spec/support/scenarios.rb` turns it into an RSpec example. RSpec loads a scenario file like a spec file, so `rspec spec/scenarios/entitlements` runs its YAML files with its Ruby specs, and `rspec path/to/scenario.yml` runs one file.

The format follows the lago-test runner (branch `test/billing-coverage`), so a scenario reads the same in both repositories. It differs where lago-api runs in process: each example gets a fresh organization (literal codes such as `seats` are fine), requests go to the test app, enqueued jobs run after each step, webhooks and activity logs are read from what the app recorded, and GraphQL steps run against the schema.

## Writing a scenario

1. Read [`spec/support/scenarios/example.yml`](../support/scenarios/example.yml), a complete file that uses most of the format.
2. Find the calls in the index at the top of [`spec/support/scenarios/actions.yml`](../support/scenarios/actions.yml). Use an action for a call it names, and add an action for a call that several scenarios make (see [Actions](#actions)). A call that only one step makes stays a plain REST or `graphql` step.
3. Check each result on the step that produces it, with an inline `expect` (see [Inline expectations](#inline-expectations)). A separate `expect` step is for values bound earlier, such as a `setup` resource.
4. Start the file with a comment: what it checks, and the code that decides it (`Entitlement::ContractEntitlementUpdateService#call`).
5. Run it with `rspec path/to/scenario.yml`. A load error names the file and the line of the step.

A scenario stays in Ruby when it needs what the format cannot express, such as a check on database rows or a stubbed service.

## File

| Key | Value |
|---|---|
| `kind` | `flow` (the only kind for now) |
| `description` | the example name |
| `tags` | RSpec tags, e.g. `[bullet]` |
| `organization` | the organization of the example (below) |
| `api_version` | 1 or 2: the prefix of relative REST paths and the version of the actions (default 1) |
| `setup` | named resources, built in order: `{ name: { type: action, attributes... } }` |
| `steps` | ordered steps: `{ action: args, as: name, error: expected error, expect: expected result, ...options }` |
| `via` | `graphql`: each action step that has a GraphQL action runs it, unless the step says `via: rest` |
| `tests` | instead of `description` and `steps`: several examples in one file (below) |
| `pins` | `[BUG-PLANS-1]`: the scenario expects the correct behaviour of a known bug and runs as pending until it is fixed |
| `canary` | `{ guards:, fails_with: }`: the scenario is built to fail, to prove that one assertion mechanism still asserts (`spec/scenarios/canaries`) |

### Tests

A file with several examples that share their `organization` and `setup` has `tests`: a list of tests, each with its own `description` and `steps`, and optionally `setup`, `organization`, `tags`, `pins`, `at`, `api_version` and `via`. Each test runs as its own example on a new organization, after the `setup` of the file and then its own. A test cannot rebind a name of the file `setup`, and its `tags` add to the file ones; its `at`, `api_version` and `via` replace the file ones, and each key of its `organization` replaces the same key of the file one (`feature_flags: [product_catalog]` replaces the whole list of the file). Failures and load errors name the test: `test 2 step 1`.

A behaviour that REST v1, REST v2 and GraphQL share is one test per interface in the same file: `api_version: 2` on a test sends its action steps to REST v2, and `via: graphql` runs the GraphQL action of each action step that has one, unless the step says `via: rest`. The tests repeat the steps, because the payloads and the responses differ between interfaces.

```yaml
tests:
  - description: creates a feature through REST v1
    steps:
      - create_feature: { code: seats, name: Seats, privileges: [{ code: tier, value_type: select, config: { select_options: [small] } }] }
  - description: creates a feature through REST v2
    api_version: 2
    steps:
      - create_feature: { code: seats, name: Seats, privileges: [{ code: tier, value_type: select, select_options: [small] }] }
  - description: creates a feature through GraphQL
    via: graphql
    steps:
      - create_feature: { code: seats, name: Seats, privileges: [{ code: tier, valueType: select, config: { selectOptions: [small] } }] }
        permissions: [features:create]
```

```yaml
setup:
  seats: { type: create_feature, code: seats, name: Seats }
tests:
  - description: reads a feature
    steps:
      - get_feature: { code: seats }
        expect: { name: Seats }
  - description: refuses a code in use
    steps:
      - create_feature: { code: seats, name: Other }
        error: { status: 422, code: validation_errors, details: { code: [value_already_exist] } }
```

## Organization

```yaml
organization:
  feature_flags: [product_catalog]           # keys of app/config/feature_flags.yaml
  premium: true                              # License.premium? (default false)
  premium_integrations: [api_permissions]    # Organization::PREMIUM_INTEGRATIONS
  webhook_endpoint: true                     # default: one endpoint when a step reads
                                             # `webhooks`, none otherwise
  self_serve: true                           # self-serve enabled, as the shared context
                                             # "with self-serve enabled" does
  sandbox:                                   # a sandbox of the organization
    feature_flags: [product_catalog]
    premium_integrations: []
```

The organization is bound as `$organization` (`$organization.id`), and its sandbox as `$sandbox`. `webhooks` and `activity_logs` read the organization, never the sandbox.

## References and times

A step binds its result under the name of its action (`- get: ...` binds `$get`, `- get_contract: ...` binds `$get_contract`), or under `as` when it has one; a later step with the same name replaces it. `expect` binds nothing. A `setup` resource is bound under its name.

Values starting with `$` are references: `$plan` is the bound value and `$plan.entitlements.0.feature_code` digs into it (list items by index). A reference must name a resource or a step bound before it: a file with an unknown name fails to load.

`@now`, `@now+10d` and `@now-1h` (units s, m, h, d) are times in iso8601, resolved when the step runs, on the clock of the example (see `travel`). Expected values resolve references and times too: `{ ~time: "@now+1d" }` matches a time one day after the step runs.

## Setup

A resource in `setup` is a hash of attributes with a `type`, the action that builds it; the type defaults to the name of the resource. Without attributes, `customer:` is enough, and `other: customer` gives the type alone. The builders call the API, as a user would, and bind the resource of the response (`$customer.external_id`). Their attributes are merged over these defaults (`<name>` is the name of the resource):

| Type | Call or source | Defaults |
|---|---|---|
| `billable_metric` | `POST /api/v1/billable_metrics` | `{ code: <name>, name: <name>, aggregation_type: count_agg }` |
| `customer` | `POST /api/v1/customers` | `{ external_id: <name>, name: <name>, currency: USD }` |
| `feature` | `POST /api/v1/features` | `{ code: <name>, name: <name>, privileges: [] }` |
| `plan` | `POST /api/v1/plans` | `{ code: <name>, name: <name>, interval: monthly, amount_cents: 0, amount_currency: USD, pay_in_advance: false }` |
| `catalog_plan` | `POST /api/v2/plans` | `{ code: <name>, name: <name>, currency: USD }` |
| `subscription` | `POST /api/v1/subscriptions` | `{ external_id: <name>, external_customer_id: $customer.external_id, plan_code: $plan.code }` |
| `contract` | `POST /api/v2/contracts` | `{ external_id: <name>, code: <name>, external_customer_id: $customer.external_id, plan_code: $catalog_plan.code, started_at: "@now" }` |
| `api_key` | factory (no endpoint creates one) | `permissions: { plan: [read] }` (`ApiKey::RESOURCES`); used by REST steps with `api_key:` |
| `membership` | factory | `role: admin \| manager \| finance` (default admin), also a member of the sandbox with the same role when there is one; used by GraphQL steps with `user:` |
| `value` | none | `value: ...` binds a value, its references and times resolved; `text: "/api/v2/plans/$plan.code"` binds a string with its references replaced. `value` is also a step (`- value: { value: ... }` with `as:`) |

A resource built through the API, or an `api_key`, takes `organization: $sandbox` to be created in the sandbox (the API builders call the API with the sandbox API key).

## Steps

A step without arguments is a string (`- webhooks`), or a key without a value when it has options (`- webhooks:` then `expect:`). Every step runs the jobs it enqueued (`perform_all_enqueued_jobs`) before the next one.

### REST

`get`, `post`, `put`, `patch`, `delete`, with the path as argument. A relative path is called under `/api/v<api_version>/`; a path starting with `/` is called as written (`/api/v2/features`). References in a path are escaped. Options next to the verb:

| Option | Value |
|---|---|
| `body` | the JSON body, sent as written (post, put, patch, delete) |
| `params` | the query string, on any verb; references resolved (`after: $page1.meta.next_cursor`). A query string written in the path is kept on every verb (`post: features?expands[]=privileges`), and `params` are added after it |
| `raw` | `true` binds the whole response body; by default the step binds the value under its root key, `meta` left out (`contract_entitlements` gives the list) |
| `api_key` | `$limited`: the request uses this `api_key` resource (default: the first API key of the organization) |
| `organization` | `$sandbox`: the request uses the first API key of the sandbox |

```yaml
- post: features?expands[]=privileges          # no action has a query string
  body: { feature: { code: seats, name: Seats, privileges: [] } }
- patch: plans/pro/entitlements/seats/values/tier   # no action names a PATCH of a value
  body: { value: gold }
```

### Errors

A request that answers 4xx or 5xx fails the step, unless the step has an `error`, which it must then match. A step with `error` binds nothing and takes no `expect`.

```yaml
error: { status: 422, code: validation_errors, details: { value: [value_is_invalid] } }
```

| Key | Matches |
|---|---|
| `status` | the HTTP status |
| `code` | `code` of the body (REST v1 and v2), or the `code` extension of a GraphQL error |
| `details` | `error_details` (v1), `details` (v2) or the `details` extension (GraphQL), compared like `~exact` (every key, in every nested hash). In native v2 it is a list: `details: [{ code: value_is_invalid, field: value, meta: {} }]` |

Each key is optional; the ones given must match (a GraphQL `error` often gives `code` alone).

### GraphQL

`graphql`, with the query as argument (a YAML block), run on `LagoApiSchema` as an app user (`execute_graphql`). Options:

| Option | Value |
|---|---|
| `variables` | the variables, camelCase as in the schema |
| `user` | `$finance`: the `membership` resource that runs it (default: an admin member, created on first use) |
| `organization` | `$sandbox`: the current organization of the request; the user runs it through its sandbox membership |
| `permissions` | `[contracts:update]`: the permissions of the request (`config/permissions.yml`; default: every permission of the role) |
| `raw` | `true` binds the whole response (`data` and `errors`); by default the step binds the value of the single field of `data` |
| `error` | as for REST, matched against the first error |

A GraphQL answer with errors fails the step, unless the step has an `error`.

```yaml
- graphql: |                    # the query of the update_contract_entitlement action
    mutation($contractId: ID!, $entitlement: EntitlementInput!) {
      updateContractEntitlement(input: {contractId: $contractId, entitlement: $entitlement}) { code privileges { code value } }
    }
  variables:
    contractId: $contract.lago_id
    entitlement: { featureCode: seats, privileges: [{ privilegeCode: max, value: "50" }] }
  permissions: [contracts:update]
  expect: { code: seats, privileges: [{ code: max, value: "50" }] }
```

### Actions

[`spec/support/scenarios/actions.yml`](../support/scenarios/actions.yml) names REST calls and GraphQL queries. Its header comment lists every name with its versions and path. A step with one of these names runs the call it stands for:

- `:name` in the path takes the argument `name` (`:external_id` takes `external_id`).
- The other arguments make the body, under the `root` of the action, or the query string of a `get` or `delete`.
- The step gives the value under the `response_root` of the action, or under its `root` when it has no `response_root`, and fails when the response has no such key. `raw_response: true` on the action, or `raw: true` on the step, gives the whole response. An action with none of these keys gives the response as a REST step does.
- The arguments of a GraphQL action are its variables, one per argument, or all together the one variable named by its `variable`.
- `default_params` on the action gives arguments the step can leave out, each a reference: `external_subscription_id: $subscription.external_id` on `ingest_event`. The step gets one only when it leaves it out and the resource of the reference (`subscription`) is bound before the step; otherwise the argument stays out.
- The step binds the result under the name of the action, or under `as`.
- It takes the options of a REST or `graphql` step, without `body`, `params` and `variables`.

A name can have one REST action per API version: the step runs the one of the scenario's `api_version`, or of its own `api_version:` option, and a name with a single REST action runs it in any scenario. A name can also have one GraphQL action: `via: graphql` on the step runs it instead of the REST action (`via: rest`, the default), and a name without a REST action runs its GraphQL one.

```yaml
# actions.yml
- name: update_contract_entitlement_value
  method: put
  path: /contracts/:external_id/entitlements/:feature_code/values/:privilege_code
  response_root: contract_entitlement
  api_version: 2

# a scenario
- update_contract_entitlement_value: { external_id: ctr, feature_code: seats, privilege_code: max, value: 50 }
- get_contract_entitlement: { external_id: ctr, feature_code: seats }
  as: entitlement
  expect: { values: [{ privilege_code: max, value: 50, source: contract }] }
- get_contract_entitlements: { contractId: $contract.lago_id }
  via: graphql
  expect: { collection: [{ code: seats, privileges: [{ code: max, value: "50" }] }] }
```

A new action goes in its section of `actions.yml`, and on its line of the index (a spec checks the index).

### Organization changes

`organization: { feature_flags: [product_catalog] }` changes the organization in the middle of a scenario, for example to turn the product catalog on after creating v1 data. It takes `feature_flags`, `premium_integrations` and `self_serve`; each key given replaces the value of the `organization` of the file. Binds nothing; the sandbox is not changed.

### Repeat

`repeat: 3` with `step:` runs that step 3 times, as steps `N.0` to `N.2`. In the step, `$index` is replaced by 0, 1 then 2: alone as a value it is the number, inside a text its digits. An `as` in the step needs `$index`, so that each run is bound under its own name. An `as` next to `repeat` binds the results of the runs as a list, read with `$<name>.0`, `$<name>.1`:

```yaml
- repeat: 3
  as: features
  step:
    create_feature: { code: seats_$index, name: Seats $index }
- get_feature: { code: $features.2.code }
```

The step can be any step, except another `repeat`.

### Time

`at: "2027-01-01T00:00:00Z"` (or `at: "@now+31d"`) next to a step moves the clock of the example to that time before the step runs; it keeps running from there. In a `repeat`, `at` goes on the repeated step. The `travel: <time>` step does the same on its own and binds nothing.

`at` at the top of the file, or on a test (where it replaces the one of the file), moves the clock before the setup, so every setup resource is created at that time. A setup resource takes no `at` of its own: `setup` is a hash, and its order says nothing about time.

```yaml
at: "2026-03-01T00:00:00Z"
setup:
  acme: { type: customer }
steps:
  - perform_billing:
    at: "2026-04-01T01:00:00Z"
```

### Billing

`perform_billing` runs the billing clocks (`Clock::SubscriptionsBillerJob`, `Clock::FreeTrialSubscriptionsBillerJob`) at the current time of the example, then the usage update, as `ScenariosHelper#perform_billing`. Put it after a `travel` to the billing day. Takes no argument, binds nothing.

### Webhooks

`webhooks` binds the bodies of the webhooks the app delivered to the endpoint of the organization since the previous `webhooks` step (since the end of `setup` for the first one), in the order of delivery, whatever their type. `types` keeps the ones whose `webhook_type` matches one of its patterns (`*` matches anything, `plan_entitlement.*`); a pattern that matches no type of `SendWebhookJob::WEBHOOK_SERVICES` fails to load. The webhooks of other types are still consumed by the step. A body is `{ webhook_type, object_type, organization_id, <object_type> => render }`.

```yaml
- update_plan_entitlement_value: { code: pro, feature_code: seats, privilege_code: max, value: 20 }
- webhooks: { types: [plan_entitlement.*, plan.updated] }
  expect:
    - ~exact:
        webhook_type: plan_entitlement.updated
        object_type: plan_entitlement
        organization_id: $organization.id
        plan_entitlement: { ... }
- update_plan_entitlement_value: { code: pro, feature_code: seats, privilege_code: max, value: 20 }   # same call again
- webhooks:
  expect: []     # nothing was sent
```

### Activity logs

`activity_logs` binds the activity logs the app produced since the previous `activity_logs` step (since the end of `setup` for the first one), in the order they were produced, with the same `types` filter on `activity_type`. A log is the message sent to Kafka, parsed: `activity_type`, `activity_source`, `activity_object`, `activity_object_changes`, `resource_type`, `resource_id`, `organization_id`, `api_key_id`, `user_id`, `external_customer_id`, `external_subscription_id`, `activity_id`, `logged_at`, `created_at`.

Activity logs are on (`Utils::ActivityLog.available?`) only in a file that has an `activity_logs` step, as in a deployment with Kafka and ClickHouse; the other files run with them off.

## Expectations

`expect: { $reference: expected }` compares each reference with its expected value. An expected value is:

- a hash: the actual hash holds these keys with matching values (other keys are ignored);
- a list: the actual list has exactly these items, in this order;
- `{ ~unordered: [...] }`: the actual list has exactly these items, in any order;
- `{ ~exact: {...} }`: the actual hash has exactly these keys, with matching values, and so has every hash nested in it, in lists, `~unordered` and `~json` included; `{}` there is an empty hash. Matchers apply inside it at any depth (`lago_id: { ~format: uuid }`, `values: { ~unordered: [...] }`, `{ ~exact: $created }` in a list);
- `{ ~length: n }`: a list of `n` items;
- `{ ~length: n, ~match: expected }`: a list of `n` items, which as a whole matches `expected` (any expected value: a list, `~unordered`, `~exact`, ...). A failure shows the actual length next to the projected list;
- `{ ~not: value }`: any value but this one;
- `{ ~format: uuid | timestamp | timestamp_usec | date }`: a string of that format (`timestamp` is `2026-01-01T00:00:00Z`, `timestamp_usec` is `2026-01-01T00:00:00.000000Z`, `date` is `2026-01-01`);
- `{ ~time: value }`: a time in the same second (`...Z` and `....000000Z`);
- `{ ~decimal: value }`: a number or a numeric string of the same value (`"1550.0"` for `1550`);
- `{ ~json: expected }`: a string holding JSON whose parsed value matches;
- any other value: equality (`null` included).

Matchers start with `~`, so an expected key named `format` or `json` is a plain key. A hash with a `~` key must be one matcher alone, except `~match`, which goes with `~length`: the loader refuses `~` keys that are not matchers, and a matcher next to other keys.

A reference to a whole resource in an expected value stands for its value: `$fetched: { ~exact: $created }` compares every key of both.

### Inline expectations

A REST, `graphql`, action, `webhooks` or `activity_logs` step takes `expect: expected`, compared the same way with the result the step binds, once the step and its jobs have run. The step still binds its result under `as` (or its action) for later steps. A step with `error` takes no `expect`, and the expected value cannot refer to the step itself.

```yaml
- get_contract: { external_id: ctr }
  expect: { status: active, plan_code: pro }
- webhooks: { types: [contract_entitlement.*] }
  expect: []
- expect:                      # a value bound earlier, here a `setup` resource
    $contract: { status: active }
```

`because:` next to `expect` explains how the expected values come out: the computation of an amount, or the rule behind a status. A failed `expect` prints it above the expected and actual values, so the reader of the failure sees the reason without opening the file. The comment at the top of the file says what the scenario checks and which code decides it; the reason of each expected value goes in `because`.

```yaml
- put: invoices/$draft.lago_id/refresh
  because: |
    The refresh rebuilds the fees from the charge as it is now:
    100 units at 2.00 = 20_000 cents.
  expect: { fees_amount_cents: 20000 }
```

## Pins

A scenario that finds a bug expects the correct behaviour and carries `pins: [BUG-PLANS-1]`, ids numbered per area (`BUG-<AREA>-<n>`, uppercase words joined by `-`, then a number); the first comment line names the bug. It runs as pending: RSpec reports it while it fails, and fails the run once it passes, so the pin is removed with the fix.

## Load errors

A file under `spec/scenarios` is cached in `tmp/cache/scenarios`, keyed by its content, the runner's code, `actions.yml` and the app lists it checks names against, so a change to any of them loads it again. Delete the folder to drop the cache.

A load error (unknown key, action or option, invalid reference, unknown flag, permission, webhook type or format) names the file and the line of the step. Some keys of a step cannot go together, as listed with their reason in `CONFLICTING_KEYS` (spec/support/scenarios.rb): `error` with `expect`, `as` or `raw`, and `body` on a `get`.
