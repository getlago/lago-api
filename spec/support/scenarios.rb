# frozen_string_literal: true

require "cgi"
require "json"
require "yaml"

# Declarative scenarios: a YAML file under spec/scenarios describes one
# example, and this runner turns it into an RSpec example. spec/scenarios/README.md
# documents the format, spec/support/scenarios/example.yml is a complete file
# and spec/support/scenarios/actions.yml names the REST and GraphQL calls.
module Scenarios
  KINDS = %w[flow].freeze
  TOP_LEVEL_KEYS = %w[kind description tags organization api_version at setup steps interfaces tests pins canary].freeze
  # The keys of one test of `tests`: it runs with the `organization` and `setup` of the file.
  TEST_KEYS = %w[description tags at setup steps interfaces pins].freeze
  # The blocks of steps of `interfaces`: each one runs as its own example, with this api_version or `via`.
  INTERFACES = {"v1" => {"api_version" => 1}, "v2" => {"api_version" => 2}, "graphql" => {"via" => "graphql"}}.freeze
  ORGANIZATION_KEYS = %w[feature_flags premium premium_integrations webhook_endpoint self_serve sandbox].freeze
  SANDBOX_KEYS = %w[feature_flags premium_integrations].freeze
  # The organizations a request can run in.
  ORGANIZATION_REFERENCES = %w[$organization $sandbox].freeze
  # ENV of the shared context "with self-serve enabled".
  SELF_SERVE_ENV = {"LAGO_SELF_SERVE_ENABLED" => "true", "LAGO_SELF_SERVE_REQUIRE_PAYMENT_METHOD" => "false"}.freeze
  API_VERSIONS = [1, 2].freeze
  HTTP_VERBS = %w[get post put patch delete].freeze

  # The `setup` builders that call the API: the endpoint, the root key of the
  # body and of the response, and the defaults merged under the attributes.
  API_BUILDERS = {
    "customer" => {path: "/api/v1/customers", root: "customer",
                   defaults: ->(name) { {"external_id" => name, "name" => name, "currency" => "USD"} }},
    "feature" => {path: "/api/v1/features", root: "feature",
                  defaults: ->(name) { {"code" => name, "name" => name, "privileges" => []} }},
    "plan" => {path: "/api/v1/plans", root: "plan",
               defaults: lambda { |name|
                 {"code" => name, "name" => name, "interval" => "monthly", "amount_cents" => 0,
                  "amount_currency" => "USD", "pay_in_advance" => false}
               }},
    "billable_metric" => {path: "/api/v1/billable_metrics", root: "billable_metric",
                          defaults: lambda { |name|
                            {"code" => name, "name" => name, "aggregation_type" => "count_agg"}
                          }},
    "catalog_plan" => {path: "/api/v2/plans", root: "plan",
                       defaults: ->(name) { {"code" => name, "name" => name, "currency" => "USD"} }},
    "subscription" => {path: "/api/v1/subscriptions", root: "subscription",
                       defaults: lambda { |name|
                         {"external_id" => name, "external_customer_id" => "$customer.external_id",
                          "plan_code" => "$plan.code"}
                       }},
    "contract" => {path: "/api/v2/contracts", root: "contract",
                   defaults: lambda { |name|
                     {"external_id" => name, "code" => name, "external_customer_id" => "$customer.external_id",
                      "plan_code" => "$catalog_plan.code", "started_at" => "@now"}
                   }}
  }.freeze
  # The builders that create records with a factory, as no endpoint creates them.
  FACTORY_BUILDERS = %w[api_key membership].freeze
  ROLES = %w[admin manager finance].freeze
  ACTIONS = (API_BUILDERS.keys + FACTORY_BUILDERS + %w[value] + HTTP_VERBS +
             %w[graphql travel perform_billing webhooks activity_logs expect organization]).freeze
  # The organization keys an `organization` step can change.
  ORGANIZATION_STEP_KEYS = %w[feature_flags premium_integrations self_serve].freeze

  # The options each action takes next to its argument.
  OPTIONS = {
    "http" => %w[as error expect body params raw api_key organization],
    "graphql" => %w[as error expect variables user permissions raw organization],
    # The actions of spec/support/scenarios/actions.yml: their arguments are the body, the query or the variables.
    "http_alias" => %w[as error expect raw api_key organization api_version via],
    "graphql_alias" => %w[as error expect user permissions raw organization via],
    "builder" => %w[as error organization],
    "factory" => %w[as organization],
    "events" => %w[as expect],
    "default" => %w[as],
    "none" => []
  }.freeze
  ALL_OPTIONS = OPTIONS.values.flatten.uniq.freeze
  # Keys of one step, its action or its options, that cannot go together, with the reason.
  CONFLICTING_KEYS = {
    %w[error expect] => "`error` checks the response, and the step gives no result to `expect`",
    %w[error as] => "a step that answers an error binds nothing",
    %w[error raw] => "`raw` has no effect on an error",
    %w[get body] => "a GET sends no body: use `params`"
  }.freeze
  ERROR_KEYS = %w[status code details].freeze
  EVENT_KEYS = %w[types].freeze

  # Shown in a failure for an expected key the actual value does not have.
  MISSING = "<missing>"
  # The one-key hashes that are matchers, not expected hashes.
  # The keys of each matcher, sorted: `~length` alone or with `~match`.
  MATCHERS = [["~unordered"], ["~exact"], ["~not"], ["~format"], ["~time"], ["~decimal"], ["~json"], ["~length"],
    ["~length", "~match"]].freeze
  REFERENCE = /\A\$(?<name>[a-z_][a-z0-9_]*)(?:\.(?<path>[\w.]+))?\z/
  # A reference inside a request path or a `text`, e.g. `contracts/$contract.external_id/entitlements`.
  PATH_REFERENCE = /\$[a-z_][a-z0-9_]*(?:\.\w+)*/
  TIME = /\A@now(?:(?<sign>[+-])(?<count>\d+)(?<unit>[smhd]))?\z/
  TIME_UNITS = {"s" => 1, "m" => 60, "h" => 3600, "d" => 86_400}.freeze
  FORMATS = {
    "uuid" => /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/,
    "timestamp" => /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/,
    "timestamp_usec" => /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z\z/,
    "date" => /\A\d{4}-\d{2}-\d{2}\z/
  }.freeze
  # The endpoint of the organization: the runner records what the app posts to it.
  WEBHOOK_URL = "https://webhooks.scenarios.test/lago"
  ACTIVITY_LOGS_TOPIC = "scenarios_activity_logs"

  # `steps` holds the `setup` resources first, then the steps, each as
  # `{"action", "args", "options", "line", "label"}`.
  Scenario = Struct.new(:file, :description, :tags, :organization, :api_version, :steps, :setup_size, :pins,
    :canary, :activity_logs, :interface, keyword_init: true)

  # Raised when a scenario file is invalid, before any request.
  class InvalidScenario < StandardError; end
end

require_relative "scenarios/lines"
require_relative "scenarios/rules"
require_relative "scenarios/aliases"
require_relative "scenarios/loader"
require_relative "scenarios/runner"
require_relative "scenarios/rspec_loader"
