# frozen_string_literal: true

require_relative "../../gems/scenarist/lib/scenarist"
%w[
  adapters/rspec http http/rails_session graphql jobs time_travel time_travel/active_support_clock
  recorded_calls recorded_calls/webmock catalog builders active_record_values
].each { |file| require_relative "../../gems/scenarist/lib/scenarist/#{file}" }

# Declarative scenarios: a YAML file under spec/scenarios describes examples, and Scenarist
# (gems/scenarist) turns it into RSpec examples. This module holds the Lago vocabulary, as Scenarist
# extensions: spec/scenarios/README.md documents it, spec/support/scenarios/example.yml is a complete
# file and spec/support/scenarios/actions.yml names the REST and GraphQL calls.
module Scenarios
  ROOT = File.expand_path("../scenarios", __dir__)
  ACTIONS_FILE = File.expand_path("scenarios/actions.yml", __dir__)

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

  # The Lago configuration, for a spec.
  def self.configuration
    Scenarist.configurations.fetch(:lago)
  end
end

# The extensions that do not have their own file yet.
require_relative "scenarios/legacy"

%w[env organizations api_keys interfaces members billing webhooks activity_logs].each do |file|
  require_relative "scenarios/#{file}"
end

# The order matters for the hooks: the organization exists before the recorders that need it start.
Scenarist.configure(:lago, root: Scenarios::ROOT) do |config|
  api_keys = Scenarios::ApiKeys.new
  interfaces = Scenarios::Interfaces.new
  members = Scenarios::Members.new

  config.adapter = Scenarist::Adapters::RSpec.adapter
  config.use Scenarist::Standard
  config.use Scenarist::ActiveRecordValues
  config.use Scenarist::Http,
    transport: Scenarist::Http::RailsSession.new,
    authenticate: api_keys.method(:authenticate),
    base_path: interfaces.method(:base_path),
    unwrap: Scenarist::Http::Envelope.new(ignore: %w[meta]),
    error: Scenarios::ApiKeys::ERROR
  config.use Scenarist::GraphQL, executor: members
  config.use Scenarist::Jobs, drain: ->(context) { context.host.perform_all_enqueued_jobs }
  config.use Scenarist::TimeTravel, clock: Scenarist::TimeTravel::ActiveSupportClock.new
  config.use Scenarist::Builders, api: Scenarios::API_BUILDERS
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
