# frozen_string_literal: true

# The setup of a team that uses the library for its own application: every piece below is registered
# from outside the library, through its public extension API.
require "scenarist"
require "scenarist/adapters/rspec"
require "scenarist/http"
require "scenarist/http/rack"
require "scenarist/jobs"
require "scenarist/time_travel"
require "scenarist/recorded_calls"
require "scenarist/recorded_calls/patterns"
require "scenarist/builders"
require "scenarist/catalog"
require "scenarist/catalog/http_entry"
require_relative "app"

module Sample
  # A custom file key: `tenant: { name: acme }` creates the tenant every request of the scenario runs
  # as, and binds it as `$tenant`. It is also the custom authentication of the HTTP steps.
  class Tenants
    def install(config)
      config.key "tenant",
        merge: :merge,
        default: {},
        validate: ->(tenant, at) { at.call("`tenant` takes `name`") unless tenant.is_a?(Hash) && (tenant.keys - %w[name]).empty? },
        binds: ->(_tenant) { %w[tenant] },
        metadata: ->(tenant) { {tenant: tenant.fetch("name", "acme")} }
      config.before_scenario do |context|
        context.bind("tenant", App.create_tenant(context.scenario.key("tenant").fetch("name", "acme")))
      end
      config.normalize(App::Tenant) { |tenant| {"name" => tenant.name} }
    end

    def authenticate(request, context, _step)
      request.headers["X-Token"] = context.bindings.fetch("tenant").token
    end
  end

  # A custom action: `ship_order: <code>` ships an order without an endpoint.
  class Shipping
    def install(config)
      config.action "ship_order",
        takes: %w[expect],
        validate: ->(step, at, _load) { at.call("`ship_order` takes the code of an order") unless step.args.is_a?(String) },
        call: ->(context, step) { App.ship(context.bindings.fetch("tenant"), step.args) }
    end
  end

  # A custom matcher: `{ ~between: [1, 5] }` matches a number from 1 to 5.
  class Matchers
    def install(config)
      config.matcher "~between",
        validate: lambda { |expected, at, _matching|
          at.call("`~between` takes two numbers") unless expected["~between"].is_a?(Array) && expected["~between"].size == 2
        },
        project: lambda { |actual, expected, _matching|
          low, high = expected["~between"]
          (actual.is_a?(Numeric) && actual.between?(low, high)) ? expected : actual
        }
    end
  end

  # A custom kind of file: `kind: smoke` lists paths, and each of them must answer. Its content is
  # mapped to the default schema.
  class Smoke
    def install(config)
      config.kind "smoke", translate: lambda { |data|
        data.except("kind", "paths").merge("steps" => Array(data["paths"]).map { |path| {"get" => path, "raw" => true} })
      }
    end
  end

  # The clock of the application, for the time steps.
  class Clock
    def travel(_context, time)
      App.travel(time)
    end

    def now(_context)
      App.now
    end

    def reset(_context)
      App.travel(Time.now)
    end
  end

  # The error shape of the application: the `error` option of a step is compared with it.
  ERROR = ->(response, body) { {"status" => response.status, "code" => body["code"], "details" => body["details"]} }
  ROOT = File.expand_path("scenarios", __dir__)
  EXTENSIONS = %i[standard http tenants jobs time_travel notifications builders catalog shipping matchers smoke].freeze

  # Installs the vocabulary of the team, without the extensions of `except`.
  def self.install(config, except: [])
    tenants = Tenants.new
    installers = {
      standard: -> { config.use Scenarist::Standard },
      http: lambda {
        config.use Scenarist::Http,
          transport: Scenarist::Http::Rack.new(App),
          authenticate: tenants.method(:authenticate),
          base_path: "/",
          unwrap: Scenarist::Http::Envelope.new(single_key: true, ignore: %w[meta]),
          error: ERROR
      },
      tenants: -> { config.use tenants },
      jobs: -> { config.use Scenarist::Jobs, drain: App.method(:run_jobs) },
      time_travel: -> { config.use Scenarist::TimeTravel, clock: Clock.new },
      notifications: lambda {
        config.use Scenarist::RecordedCalls,
          name: "notifications",
          filter: Scenarist::RecordedCalls::Patterns.new(argument: "events", field: "event", known: -> { %w[order.shipped] }),
          start: ->(context, recorder) { App.notifier = ->(payload) { recorder.record(context, payload) } }
      },
      builders: lambda {
        config.use Scenarist::Builders,
          steps: {"order" => {
            defaults: ->(name) { {"code" => name, "quantity" => 1} },
            takes: %w[error],
            step: ->(attributes) { {"post" => "/orders", "body" => {"order" => attributes}, "response_root" => "order"} }
          }}
      },
      catalog: -> { config.use Scenarist::Catalog, file: File.expand_path("actions.yml", __dir__), types: [Scenarist::Catalog::HttpEntry.new] },
      shipping: -> { config.use Shipping },
      matchers: -> { config.use Matchers },
      smoke: -> { config.use Smoke }
    }
    (EXTENSIONS - except).each { |name| installers.fetch(name).call }
    config
  end

  # The configuration of the team, built again for a spec.
  def self.build(except: [])
    Scenarist.build(:sample) { |config| install(config, except:) }
  end
end

Scenarist.configure(:sample, root: Sample::ROOT) do |config|
  config.adapter = Scenarist::Adapters::RSpec.adapter
  Sample.install(config)
end

# A second team in the same suite, with another vocabulary and another suffix.
Scenarist.configure(:other_team, root: File.expand_path("other_team", __dir__), pattern: "**/*.scenario.yaml") do |config|
  config.adapter = Scenarist::Adapters::RSpec.adapter
  config.use Scenarist::Standard
  config.action "say", takes: %w[expect], call: ->(_context, step) { "#{step.args}!" }
end
