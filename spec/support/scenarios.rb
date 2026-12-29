# frozen_string_literal: true

require_relative "../../gems/scenarist/lib/scenarist"
%w[
  adapters/rspec http http/rails_session graphql jobs time_travel time_travel/active_support_clock
  recorded_calls recorded_calls/patterns recorded_calls/webmock catalog catalog/http_entry catalog/graphql_entry
  builders active_record_values
].each { |file| require_relative "../../gems/scenarist/lib/scenarist/#{file}" }

# Declarative scenarios: a YAML file under spec/scenarios describes examples, and Scenarist
# (gems/scenarist) turns it into RSpec examples. This module holds the Lago vocabulary, as Scenarist
# extensions: spec/scenarios/README.md documents it, spec/support/scenarios/example.yml is a complete
# file and spec/support/scenarios/actions.yml names the REST and GraphQL calls.
module Scenarios
  ROOT = File.expand_path("../scenarios", __dir__)
  ACTIONS_FILE = File.expand_path("scenarios/actions.yml", __dir__)
  # A loaded file is kept in tmp/, since a rerun then skips its parse and its checks. What a load reads
  # besides the file: this code, the actions and the app lists the extensions check names against.
  CACHE = {
    dir: File.expand_path("../../tmp/cache/scenarios", __dir__),
    depends_on: [
      __FILE__,
      File.expand_path("scenarios/*.{rb,yml}", __dir__),
      lambda {
        [FeatureFlag::DEFINITION.keys, Organization::PREMIUM_INTEGRATIONS, Permission::DATA.keys, ApiKey::RESOURCES,
          ApiKey::MODES, SendWebhookJob::WEBHOOK_SERVICES.keys, Clickhouse::ActivityLog::ACTIVITY_TYPES.values]
      }
    ]
  }.freeze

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

  # A builder of API_BUILDERS as the step it stands for: a POST of its attributes under the root.
  def self.api_builders
    API_BUILDERS.transform_values do |builder|
      root = builder.fetch(:root)
      {defaults: builder.fetch(:defaults), takes: %w[error],
       step: ->(attributes) { {"post" => builder.fetch(:path), "body" => {root => attributes}, "response_root" => root} }}
    end
  end

  # The Lago configuration, for a spec.
  def self.configuration
    Scenarist.configurations.fetch(:lago)
  end
end

%w[env errors organizations api_keys interfaces members billing webhooks activity_logs policies].each do |file|
  require_relative "scenarios/#{file}"
end

# The order matters for the hooks: the organization exists before the recorders that need it start.
Scenarist.configure(:lago, root: Scenarios::ROOT, cache: Scenarios::CACHE) do |config|
  api_keys = Scenarios::ApiKeys.new
  interfaces = Scenarios::Interfaces.new
  members = Scenarios::Members.new

  config.adapter = Scenarist::Adapters::RSpec.adapter
  config.use Scenarist::Standard, expected_error: Scenarios::Errors::EXPECTED
  config.format "timestamp", /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/
  config.format "timestamp_usec", /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z\z/
  config.use Scenarist::ActiveRecordValues
  config.use Scenarist::Http,
    transport: Scenarist::Http::RailsSession.new,
    authenticate: api_keys.method(:authenticate),
    base_path: interfaces.method(:base_path),
    unwrap: Scenarist::Http::Envelope.new(single_key: true, ignore: %w[meta]),
    error: Scenarios::Errors::REST
  config.use Scenarist::GraphQL, executor: members, error: Scenarios::Errors::GRAPHQL
  config.use Scenarist::Jobs, drain: ->(context) { context.host.perform_all_enqueued_jobs }
  config.use Scenarist::TimeTravel, clock: Scenarist::TimeTravel::ActiveSupportClock.new
  config.use Scenarist::Builders, steps: Scenarios.api_builders
  config.use Scenarios::Organizations
  config.use api_keys
  config.use members
  config.use Scenarios::Billing
  config.use Scenarios::Webhooks
  config.use Scenarios::ActivityLogs
  config.use interfaces
  config.use Scenarist::Catalog, file: Scenarios::ACTIONS_FILE, **interfaces.catalog_settings
  config.use Scenarios::Policies
end
