# frozen_string_literal: true

require "knapsack_pro"

# Custom Knapsack Pro config here
KnapsackPro::Adapters::RSpecAdapter.bind

# This file is copied to spec/ when you run 'rails generate rspec:install'
ENV["RAILS_ENV"] = "test"

require_relative "../config/environment"

# Explicitly require monkey patches after loading dependencies.
Dir[Rails.root.join("spec/support/monkey_patches/*.rb")].sort.each { |f| require f }

# Allow remote debugging when RUBY_DEBUG_PORT is set
if ENV["RUBY_DEBUG_PORT"]
  require "debug/open_nonstop"
else
  require "debug"
end

require "sentry/test_helper"
require "sentry/rspec"
require "webmock/rspec"
require "money-rails/test_helpers"
require "active_storage_validations/matchers"
require "karafka/testing/rspec/helpers"
require "super_diff/rspec-rails"

DatabaseCleaner.allow_remote_database_url = true

# Coverage slows the specs down. `LAGO_TEST_COVERAGE=true` writes the report to `coverage/`.
if ActiveModel::Type::Boolean.new.cast(ENV["LAGO_TEST_COVERAGE"])
  require "simplecov"

  SimpleCov.start do
    enable_coverage :branch

    add_filter %r{^/config/}
    add_filter %r{^/db/}
    add_filter "/spec/"

    add_group "Controllers", "app/controllers"
    add_group "Models", "app/models"
    add_group "Jobs", %w[app/jobs app/workers]
    add_group "Services", "app/services"
    add_group "GraphQL", "app/graphql"
  end
end

# Prevent database truncation if the environment is production
abort("The Rails environment is running in production mode!") if Rails.env.production? # rubocop:disable Rails/Exit
require "rspec/rails"
require "paper_trail/frameworks/rspec"
require "sidekiq/testing"
Sidekiq::Testing.fake!
ActiveJob::Uniqueness.test_mode!

Dir[Rails.root.join("spec/support/**/*.rb")].sort.reject { |f| f.include?("_spec.rb") }.each { |f| require f }

begin
  ActiveRecord::Migration.check_all_pending!
rescue ActiveRecord::PendingMigrationError
  FileUtils.cd(Rails.root) { system("bin/rails db:migrate:primary RAILS_ENV=test") }
end

ENV["STRIPE_API_VERSION"] ||= "2020-08-27"
# Factories use Faker URLs, which would otherwise be resolved over DNS.
ENV["LAGO_WEBHOOK_ALLOW_PRIVATE_URLS"] ||= "true"
# A thread has its own connection and does not see the rows of the example, which are not committed.
ENV["LAGO_PARALLEL_THREADS_COUNT"] = "0"

Sentry.init do |config|
  config.dsn = "https://fake@sentry.io/123"
  config.enabled_environments = ["production"]
  config.environment = :test
  config.transport.transport_class = Sentry::DummyTransport
end

require "test_prof/recipes/rspec/sample"
require "test_prof/recipes/rspec/let_it_be"
require "test_prof/recipes/rspec/factory_default"

# Records shared through `let_it_be` are frozen, so an example that modifies one raises a `FrozenError`
# instead of leaking its changes into the next examples. Use `refind: true` when an example must update it.
TestProf::LetItBe.configure do |config|
  config.default_modifiers[:freeze] = true
end

RSpec.configure do |config|
  config.include ActiveJob::TestHelper
  config.include FactoryBot::Syntax::Methods
  config.include GraphQLHelper, type: :graphql
  config.include AdminHelper, type: :request
  config.include ApiHelper, type: :request
  config.include ScenariosHelper
  config.include LicenseHelper
  config.include PdfHelper
  config.include InvoiceEmailHelper, type: :mailer
  config.include InvoiceEmailHelper, file_path: %r{/spec/scenarios/}
  config.include StripeHelper
  config.include NangoHelper
  config.include GocardlessHelper
  config.include AdyenHelper
  config.include AnrokHelper
  config.include ViesHelper
  config.include QueuesHelper
  config.include XMLHelper
  config.include AdvisoryLockHelper
  config.include EmailLockHelper
  config.include EntitlementHelper
  config.include RecaptchaHelper
  config.include SqlCaptureHelper
  config.include LockWaitHelper
  config.include ActiveSupport::Testing::TimeHelpers
  config.include ActiveStorageValidations::Matchers
  config.include Karafka::Testing::RSpec::Helpers
  config.include GraphQL::Testing::Helpers.for(LagoApiSchema)
  config.include Sentry::TestHelper

  # NOTE: these files make real API calls and should be excluded from build
  #       run them manually when needed
  config.exclude_pattern = "spec/integration/**/*_integration_spec.rb"

  # Remove this line if you're not using ActiveRecord or ActiveRecord fixtures
  config.fixture_paths = [Rails.root.join("spec/fixtures").to_s]

  # If you're not using ActiveRecord, or you'd prefer not to run each of your
  # examples within a transaction, assign false
  config.use_transactional_fixtures = false

  config.infer_spec_type_from_file_location!
  config.define_derived_metadata(file_path: Regexp.new("/spec/graphql/")) do |metadata|
    metadata[:type] = :graphql
  end
  config.define_derived_metadata(file_path: Regexp.new("/spec/scenarios/")) do |metadata|
    metadata[:type] = :request
  end
  # Native v2 renders datetimes to the microsecond: see the `:v2_timestamps` hook below.
  config.define_derived_metadata(file_path: Regexp.new("/spec/requests/api/v2/")) do |metadata|
    metadata[:v2_timestamps] = true unless metadata.key?(:v2_timestamps)
  end

  config.expect_with :rspec do |expectations|
    expectations.include_chain_clauses_in_custom_matcher_descriptions = true
  end

  config.mock_with :rspec do |mocks|
    mocks.verify_partial_doubles = true
  end

  config.shared_context_metadata_behavior = :apply_to_host_groups

  config.example_status_persistence_file_path = "tmp/rspec_examples.txt"
  config.filter_run_when_matching :focus
  config.filter_run_excluding billing_scale: true

  # Filter lines from Rails gems in backtraces.
  config.filter_rails_from_backtrace!
  # arbitrary gems may also be filtered via:
  # config.filter_gems_from_backtrace("gem name")

  config.define_derived_metadata do |meta|
    unless meta.key?(:aggregate_failures)
      meta[:aggregate_failures] = true
    end
  end
  config.define_derived_metadata(file_path: Regexp.new("/spec/scenarios/")) do |metadata|
    metadata[:with_pdf_generation_stub] = true unless metadata.key?(:with_pdf_generation_stub)
  end

  # NOTE: Database cleaner config to turn off/on transactional mode
  config.before(:suite) do |example|
    # No need for `DatabaseCleaner[:active_record, db: EventsRecord].clean_with(:deletion)`
    # because both connections are using the same database.
    DatabaseCleaner[:active_record].clean_with(:deletion)

    # Clean Clickhouse database if any test is using it.
    if RSpec.world.all_examples.any? { |ex| ex.metadata[:clickhouse] }
      WebMock.disable_net_connect!(allow: ENV.fetch("LAGO_CLICKHOUSE_HOST", "clickhouse"))
      DatabaseCleaner[:active_record, db: Clickhouse::BaseRecord].clean_with(:deletion)
    end

    WebMock.disable_net_connect!
  end

  config.include_context "with Time travel enabled", :time_travel

  config.before(:each, :with_pdf_generation_stub) do |example|
    stub_pdf_generation
  end

  config.before do |example|
    metadata = example.metadata

    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    # Like Rails.cache, auth attempts are not counted unless a spec sets a store, so that examples
    # do not share counters through the Redis.
    Auth::AttemptsThrottle.store = ActiveSupport::Cache::NullStore.new

    if (clickhouse = metadata[:clickhouse])
      WebMock.disable_net_connect!(allow: ENV.fetch("LAGO_CLICKHOUSE_HOST", "clickhouse"))

      if clickhouse.is_a?(Hash) && clickhouse[:clean_before]
        DatabaseCleaner[:active_record, db: Clickhouse::BaseRecord].clean_with(:deletion)
      end
    end
  end

  config.around(:example, :cache) do |example|
    previous_cache = Rails.cache
    Rails.cache = case example.metadata[:cache].to_sym
    when :memory
      ActiveSupport::Cache.lookup_store(:memory_store)
    when :null
      ActiveSupport::Cache.lookup_store(:null_store)
    when :redis
      ActiveSupport::Cache.lookup_store(:redis_cache_store)
    else
      raise "Unknown cache store: #{example.metadata[:cache]}"
    end
    example.run
  ensure
    Rails.cache = previous_cache
  end

  # Knapsack runs many files in one process: state set by one example must not reach the next file.
  config.after { CurrentContext.reset }

  # Restore the environment after each example, so a spec that changes a variable cannot leak it to the next file.
  config.around do |example|
    env = ENV.to_h
    example.run
  ensure
    ENV.replace(env)
  end

  config.around do |example|
    # Important to set the strategy in this block as otherwise the cleaning will always use the transaction strategy
    strategy = if example.metadata[:transaction] == false
      :deletion
    else
      :transaction
    end
    DatabaseCleaner.strategy = strategy

    # We need to set the strategy for the `events` connection as well to properly rollback changes done using the `events` connection.
    # DO NOT CHANGE `:db` to `:events` as it will not work properly with `:transaction` strategy.
    DatabaseCleaner[:active_record, db: EventsRecord].strategy = if strategy == :transaction
      :transaction
    else
      # If the `deletion` strategy is used for the default connection, we don't need to set it for the `events` connection as they are using the same database.
      DatabaseCleaner::NullStrategy.new
    end

    # Clickhouse doesn't support transaction so we default to null strategy to skip cleanup when not needed.
    DatabaseCleaner[:active_record, db: Clickhouse::BaseRecord].strategy = DatabaseCleaner::NullStrategy.new

    DatabaseCleaner.cleaning do
      example.run
    end
  end

  config.around(:example, :premium) do |example|
    lago_premium!(&example)
  end

  config.around(:each, :sentry) do |example|
    present = ENV.key?("SENTRY_DSN")
    value = ENV["SENTRY_DSN"]
    ENV["SENTRY_DSN"] = "https://fake@sentry.io/123"

    setup_sentry_test
    example.run
  ensure
    teardown_sentry_test
    if !present
      ENV.delete("SENTRY_DSN")
    else
      ENV["SENTRY_DSN"] = value
    end
  end

  config.around(:example, :bullet) do |example|
    bullet = example.metadata[:bullet].is_a?(Hash) ? example.metadata[:bullet] : {}

    example.example_group.before do
      Bullet.enable = true
      Bullet.n_plus_one_query_enable = bullet.fetch(:n_plus_one_query, true)
      Bullet.unused_eager_loading_enable = bullet.fetch(:unused_eager_loading, true)
      Bullet.start_request
    end

    example.example_group.after do
      Bullet.perform_out_of_channel_notifications if Bullet.notification?
      Bullet.end_request
      Bullet.enable = false
    end

    example.run
  end

  # WebMock.reset! keeps after_request callbacks, so a callback of an earlier example would still run,
  # with records that no longer exist.
  config.after { WebMock.reset_callbacks }

  # The last JSON response of the example: datetimes to the microsecond, dates as days. A spec of
  # an endpoint that renders a v1 payload opts out with `v2_timestamps: false`.
  config.after(:each, :v2_timestamps) do
    # The session itself, as a spec may name its subject `request` or `response`.
    session = @integration_session
    next unless session&.response&.media_type == "application/json" && session.response.body.present?

    expect(session.response.parsed_body).to have_normalized_timestamps
  end
end
