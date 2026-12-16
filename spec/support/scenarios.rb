# frozen_string_literal: true

# Declarative scenarios: a YAML file under spec/scenarios describes the
# organization, the resources, the steps and the expected values of one
# example; this runner turns it into an RSpec example. RSpec loads a scenario
# file like a spec file, so `rspec spec/scenarios/entitlements` runs its YAML
# files with its Ruby specs, and `rspec path/to/scenario.yml` runs one file.
# The format follows the lago-test runner (branch test/billing-coverage), so a
# scenario reads the same in both repositories. It differs where lago-api runs
# in process: each example gets a fresh organization (literal codes such as
# `seats` are fine), requests go to the test app, enqueued jobs run after each
# step, webhooks and activity logs are read from what the app recorded, and
# GraphQL steps run against the schema. spec/support/scenarios/example.yml is
# a complete file.
#
# A file has these keys:
#
#   kind:         flow (the only kind for now)
#   description:  the example name
#   tags:         RSpec tags, e.g. [bullet]
#   organization: the organization of the example (below)
#   api_version:  1 or 2: the prefix of relative REST paths (default 1)
#   given:        named resources, built in order: { name: { type: action, attributes... } }
#   steps:        ordered steps: { action: args, as: name, error: expected error, ...options }
#   pins:         [BUG-1]: the scenario expects the correct behaviour of a known
#                 bug and runs as pending until it is fixed
#   canary:       { guards:, fails_with: }: the scenario is built to fail, to
#                 prove that one assertion mechanism still asserts (spec/scenarios/canaries)
#
# Every file starts with a comment: what it checks, and the code that decides
# it (`Entitlement::ContractEntitlementUpdateService#call`).
#
# Organization
#
#   organization:
#     feature_flags: [product_catalog]           # keys of app/config/feature_flags.yaml
#     premium: true                              # License.premium? (default false)
#     premium_integrations: [api_permissions]    # Organization::PREMIUM_INTEGRATIONS
#     webhook_endpoint: false                    # default true: one endpoint, see `webhooks`
#
# The organization is bound as `$organization` (`$organization.id`).
#
# References and times
#
# A step binds its result under the name of its action (`- get: ...` binds
# `$get`), or under `as` when it has one; a later step with the same name
# replaces it. `expect` binds nothing. A `given` resource is bound under its
# name.
#
# Values starting with `$` are references: `$plan` is the bound value and
# `$plan.entitlements.0.feature_code` digs into it (list items by index). A
# reference must name a resource or a step bound before it: a file with an
# unknown name fails to load. `@now`, `@now+10d` and `@now-1h` (units s, m, h,
# d) are times in iso8601, resolved when the step runs, on the clock of the
# example (see `travel`). Expected values are literals.
#
# Given
#
# A resource in `given` is a hash of attributes with a `type`, the action that
# builds it; the type defaults to the name of the resource. Without attributes,
# `customer:` is enough, and `other: customer` gives the type alone. The
# builders call the API, as a user would, and bind the resource of the
# response (`$customer.external_id`); their attributes are merged over these
# defaults (`<name>` is the name of the resource):
#
#   customer:      POST /api/v1/customers  { external_id: <name>, name: <name>, currency: USD }
#   feature:       POST /api/v1/features   { code: <name>, name: <name>, privileges: [] }
#   plan:          POST /api/v1/plans      { code: <name>, name: <name>, interval: monthly,
#                                            amount_cents: 0, amount_currency: USD, pay_in_advance: false }
#   catalog_plan:  POST /api/v2/plans      { code: <name>, name: <name>, currency: USD }
#   subscription:  POST /api/v1/subscriptions { external_id: <name>, external_customer_id: $customer.external_id,
#                                            plan_code: $plan.code }
#   contract:      POST /api/v2/contracts  { external_id: <name>, code: <name>, external_customer_id:
#                                            $customer.external_id, plan_code: $catalog_plan.code, started_at: "@now" }
#   api_key:       an API key of the organization (factory: no endpoint creates one), with
#                  `permissions: { plan: [read] }` (ApiKey::RESOURCES); used by REST steps with `api_key:`
#   membership:    a member of the organization (factory), with `role: admin | manager | finance`
#                  (default admin); used by GraphQL steps with `user:`
#   value:         `value: ...` binds a value, its references and times resolved;
#                  `text: "/api/v2/plans/$plan.code"` binds a string with its references replaced
#
# Steps
#
# A step without arguments is a string. Every step runs the jobs it enqueued
# (perform_all_enqueued_jobs) before the next one.
#
# REST: `get`, `post`, `put`, `patch`, `delete`, with the path as argument.
# A relative path is called under `/api/v<api_version>/`; a path starting with
# `/` is called as written (`/api/v2/features`). References in a path are
# escaped. Options next to the verb:
#   body:    the JSON body (post, put, patch, delete)
#   params:  the query string (get, delete)
#   raw:     true binds the whole response body; by default the step binds the
#            value under its root key, `meta` left out (`contract_entitlements`
#            gives the list)
#   api_key: $limited: the request uses this `api_key` resource (default: the
#            first API key of the organization)
#
#   - post: plans/pro/entitlements
#     body: { entitlement: { feature_code: seats, values: [{ privilege_code: max, value: 10 }] } }
#   - get: contracts/ctr/entitlements
#     as: entitlements
#
# A request that answers 4xx or 5xx fails the step, unless the step has an
# `error`, which it must then match; a step with `error` binds nothing:
#   error: { status: 422, code: validation_errors, details: { value: [value_is_invalid] } }
#   status:  the HTTP status
#   code:    `code` of the body (REST v1 and v2), or the `code` extension of a GraphQL error
#   details: `error_details` (v1), `details` (v2) or the `details` extension
#            (GraphQL), compared like `exact` (every key, in every nested hash)
# Each key is optional; the ones given must match.
#
# GraphQL: `graphql`, with the query as argument (a YAML block), run on
# LagoApiSchema as an app user (execute_graphql). Options:
#   variables:   the variables, camelCase as in the schema
#   user:        $finance: the `membership` resource that runs it (default: an
#                admin member, created on first use)
#   permissions: [contracts:update]: the permissions of the request
#                (config/permissions.yml; default: every permission of the role)
#   raw:         true binds the whole response (`data` and `errors`); by
#                default the step binds the value of the single field of `data`
#   error:       as for REST, matched against the first error
#
#   - graphql: |
#       mutation($input: UpdateContractEntitlementInput!) {
#         updateContractEntitlement(input: $input) { featureCode values { privilegeCode value } }
#       }
#     variables:
#       input:
#         contractId: $contract.lago_id
#         entitlement: { featureCode: seats, privileges: [{ privilegeCode: max, value: "50" }] }
#     permissions: [contracts:update]
#     as: updated
#
# A GraphQL answer with errors fails the step, unless the step has an `error`.
#
# Time: `travel: "@now+31d"` or `travel: "2027-01-01T00:00:00Z"` moves the
# clock of the example to that time; it keeps running from there. Binds nothing.
#
# Webhooks: `webhooks` binds the bodies of the webhooks the app delivered to
# the endpoint of the organization since the previous `webhooks` step (since
# the end of `given` for the first one), in the order of delivery, whatever
# their type. `types` keeps the ones whose `webhook_type` matches one of its
# patterns (`*` matches anything, `plan_entitlement.*`); a pattern that matches
# no type of SendWebhookJob::WEBHOOK_SERVICES fails to load. The webhooks of
# other types are still consumed by the step. A body is
# `{ webhook_type, object_type, organization_id, <object_type> => render }`.
#
#   - patch: plans/pro/entitlements
#     body: { ... }
#   - webhooks: { types: [plan_entitlement.*, plan.updated] }
#   - expect:
#       $webhooks:
#         - exact:
#             webhook_type: plan_entitlement.updated
#             object_type: plan_entitlement
#             organization_id: $organization.id
#             plan_entitlement: { ... }
#   - post: ...           # same call again
#   - webhooks
#   - expect:
#       $webhooks: []     # nothing was sent
#
# Activity logs: `activity_logs` binds the activity logs the app produced since
# the previous `activity_logs` step (since the end of `given` for the first
# one), in the order they were produced, with the same `types` filter on
# `activity_type`. A log is the message sent to Kafka, parsed: `activity_type`,
# `activity_source`, `activity_object`, `activity_object_changes`,
# `resource_type`, `resource_id`, `organization_id`, `api_key_id`, `user_id`,
# `external_customer_id`, `external_subscription_id`, `activity_id`,
# `logged_at`, `created_at`. Activity logs are on (Utils::ActivityLog.available?)
# only in a file that has an `activity_logs` step, as in a deployment with
# Kafka and ClickHouse; the other files run with them off.
#
# Expectations: `expect: { $reference: expected }` compares each reference
# with its expected value:
# - a hash: the actual hash holds these keys with matching values (other keys
#   are ignored);
# - a list: the actual list has exactly these items, in this order;
# - `{ unordered: [...] }`: the actual list has exactly these items, in any order;
# - `{ exact: {...} }`: the actual hash has exactly these keys, with matching
#   values, and so has every hash nested in it;
# - `{ not: value }`: any value but this one;
# - `{ format: uuid | timestamp | timestamp_usec | date }`: a string of that
#   format (`timestamp` is `2026-01-01T00:00:00Z`, `timestamp_usec` is
#   `2026-01-01T00:00:00.000000Z`, `date` is `2026-01-01`);
# - `{ time: value }`: a time at the same instant (`...Z` and `....000000Z`);
# - `{ decimal: value }`: a number or a numeric string of the same value
#   (`"1550.0"` for `1550`);
# - `{ json: expected }`: a string holding JSON whose parsed value matches;
# - any other value: equality (`null` included).
# A reference to a whole resource in an expected value stands for its value:
# `$fetched: { exact: $created }` compares every key of both.
#
# Pins: a scenario that finds a bug expects the correct behaviour and carries
# `pins: [BUG-1]` (ids match /\A[A-Z]+-\d+\z/). It runs as pending: RSpec
# reports it while it fails, and fails the run once it passes, so the pin is
# removed with the fix.
#
# A load error (unknown key, action or option, invalid reference, unknown flag,
# permission, webhook type or format) names the file and the line of the step.
module Scenarios
end
