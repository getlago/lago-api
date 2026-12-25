# frozen_string_literal: true

require "scenarist/graphql"
require "scenarist/catalog/http_entry"
require "scenarist/catalog/graphql_entry"

RSpec.describe Scenarist::Catalog do
  let(:http) { described_class::HttpEntry.new }
  let(:graphql) { described_class::GraphQLEntry.new }
  let(:types) { [http, graphql] }
  let(:pick) { nil }
  let(:catalog) { described_class.new(file: scenario_file(""), types:, pick:) }

  def entries(yaml, taken: [])
    catalog.load(scenario_file(yaml), taken:)
  end

  describe "#load" do
    it "gives the entries by name, each with the entry type that has its key" do
      loaded = entries("- { name: x, method: get, path: x }\n- { name: y, graphql: \"query { b }\" }\n")

      expect(loaded.transform_values { |definitions| catalog.type_of(definitions.first).name }).to eq("x" => :http, "y" => :graphql)
    end

    {
      "a hash of actions" => ["x: { method: get, path: x }\n", /the file must hold a list of actions/],
      "an action without a name" => ["- { method: get, path: x }\n", /action 1 must be a hash with a `name`/],
      "a name that is already an action" => ["- { name: post, method: post, path: x }\n", /`post`: is already an action or an option/],
      "an entry of no known type" => ["- { name: x, grpc: Orders/Get }\n", /`x`: an action has one of method, graphql/],
      "a key its entry type does not have" => [
        "- { name: x, method: get, path: x, body: {} }\n",
        /`x`: an HTTP action takes name, method, path, root, response_root, raw_response, default_params, not \["body"\]/
      ],
      "what its entry type refuses" => ["- { name: x, method: fetch, path: x }\n", /`x`: `method` must be one of get, post/],
      "default params that are not references" => [
        "- { name: x, method: get, path: x, default_params: { a: plain } }\n",
        /`x`: `default_params` takes a hash of arguments, each a reference such as `\$order.id`/
      ],
      "two entries under one name" => [
        "- { name: x, method: get, path: x }\n- { name: x, graphql: \"query { b }\" }\n",
        /`x` has more than one entry: the catalog needs a `pick` to choose one/
      ]
    }.each do |invalid, (yaml, message)|
      it "refuses #{invalid}" do
        expect { entries(yaml, taken: %w[post]) }.to raise_error(Scenarist::InvalidScenario, message)
      end
    end

    context "with a pick" do
      let(:pick) do
        Class.new do
          def call(_name, entries, _step, _load) = entries.first

          def validate(name, entries, invalid) = (invalid.call("`#{name}` has too many entries") if entries.size > 2)
        end.new
      end

      it "accepts several entries under one name, unless the pick refuses them" do
        expect(entries("- { name: x, method: get, path: x }\n- { name: x, graphql: \"query { b }\" }\n")["x"].size).to eq(2)
        expect { entries("- { name: x, method: get, path: x }\n" * 3) }.to raise_error(Scenarist::InvalidScenario, /`x` has too many entries/)
      end
    end
  end

  describe "an HTTP entry" do
    let(:http) { described_class::HttpEntry.new(label: "a REST action", keys: {"version" => ->(version, at) { at.call("`version` must be 1 or 2") unless [1, 2].include?(version) }}) }

    it "reads the response under response_root, else root, or whole with raw_response" do
      loaded = entries(<<~YAML)
        - { name: rooted, method: post, path: x, root: order }
        - { name: response_rooted, method: post, path: x, root: line, response_root: order_line }
        - { name: whole, method: get, path: x, raw_response: true }
        - { name: plain, method: get, path: x }
      YAML

      expect(loaded.transform_values { |definitions| http.response_options(definitions.first) }).to eq(
        "rooted" => {"response_root" => "order"},
        "response_rooted" => {"response_root" => "order_line"},
        "whole" => {"raw" => true},
        "plain" => {}
      )
    end

    {
      "an unknown method" => ["- { name: x, method: fetch, path: x }\n", /`x`: `method` must be one of get, post/],
      "an entry without a path" => ["- { name: x, method: get }\n", /`x`: `path` takes a path/],
      "an unknown key, with its label and its own keys" => [
        "- { name: x, method: get, path: x, body: {} }\n",
        /`x`: a REST action takes name, method, path, root, response_root, raw_response, version, default_params, not \["body"\]/
      ],
      "a key of its own with a value it refuses" => ["- { name: x, method: get, path: x, version: 3 }\n", /`x`: `version` must be 1 or 2/],
      "a response_root equal to root" => [
        "- { name: x, method: post, path: x, root: a, response_root: a }\n", /`x`: `response_root` is the same as `root`/
      ],
      "an empty response_root" => ["- { name: x, method: get, path: x, response_root: '' }\n", /`x`: `response_root` takes a key/],
      "a response_root with raw_response" => [
        "- { name: x, method: get, path: x, response_root: a, raw_response: true }\n", /`x`: `response_root` and `raw_response` cannot go together/
      ],
      "a raw_response that is not true" => ["- { name: x, method: get, path: x, raw_response: yes_please }\n", /`x`: `raw_response` takes true/]
    }.each do |invalid, (yaml, message)|
      it "refuses #{invalid}" do
        expect { entries(yaml) }.to raise_error(Scenarist::InvalidScenario, message)
      end
    end
  end

  describe "a GraphQL entry" do
    it "passes the arguments as variables, or under its `variable`" do
      loaded = entries("- { name: x, graphql: \"mutation($input: X!) { x(input: $input) }\", variable: input }\n- { name: y, graphql: q }\n")

      expect(graphql.variables(loaded["x"].first, {"code" => "a"})).to eq("input" => {"code" => "a"})
      expect(graphql.variables(loaded["y"].first, {"code" => "a"})).to eq("code" => "a")
    end

    it "refuses a key of another entry type, and a query that is not a text" do
      expect { entries("- { name: x, graphql: \"query { x }\", path: x }\n") }
        .to raise_error(Scenarist::InvalidScenario, /`x`: a GraphQL action takes name, graphql, variable, default_params, not \["path"\]/)
      expect { entries("- { name: x, graphql: 3 }\n") }.to raise_error(Scenarist::InvalidScenario, /`x`: `graphql` takes a query/)
    end
  end

  describe "the steps of its entries" do
    let(:file) do
      scenario_file(<<~YAML)
        - { name: create_order, method: post, path: orders, root: order }
        - { name: get_order, method: get, path: "orders/:code", default_params: { code: $order.code } }
        - { name: cancel_order, graphql: "mutation($input: Cancel!) { cancel(input: $input) }", variable: input }
        - { name: find_order, method: get, path: "orders/:code" }
        - { name: find_order, graphql: "query($code: ID!) { order(code: $code) { status } }" }
      YAML
    end
    # Chooses the entry of a step by the type its `through` option names, else its first entry.
    let(:pick) do
      each_catalog = -> { catalog }
      Class.new do
        define_method(:call) do |name, entries, step, _load|
          wanted = step.options["through"]&.to_sym
          next entries.first unless wanted

          entries.find { |entry| each_catalog.call.type_of(entry).name == wanted } || raise(ArgumentError, "`#{name}` has no #{wanted} entry")
        end
      end.new
    end
    let(:catalog) { described_class.new(file:, types:, pick:, strip: %w[through]) }
    let(:config) do
      each_catalog = catalog
      Scenarist.build do |each_config|
        each_config.use Scenarist::Standard
        each_config.use Scenarist::Http, transport: ->(*) {}
        each_config.use Scenarist::GraphQL, executor: ->(*) {}
        each_config.option "through", on: [:catalog]
        each_config.option "token", on: %i[http catalog_http]
        each_config.use each_catalog
      end
    end

    def steps(yaml)
      load_scenario(config, yaml).steps.map { |step| [step.action, step.args, step.options, step.name] }
    end

    it "expands a step into the HTTP step of its entry, with its arguments in the path, the body or the query" do
      expect(steps(<<~YAML)).to eq([
        description: x
        steps:
          - create_order: { code: a }
            as: order
            token: t
          - get_order: { expand: lines }
          - get_order: { code: a b }
      YAML
        ["post", "orders", {"response_root" => "order", "token" => "t", "body" => {"order" => {"code" => "a"}}}, "order"],
        ["get", "orders/$order.code", {"params" => {"expand" => "lines"}}, "get_order"],
        ["get", "orders/a%20b", {}, "get_order"]
      ])
    end

    it "rewrites the path of an HTTP entry with the `path` of its entry type" do
      versioned = described_class::HttpEntry.new(path: ->(path, definition) { "/v#{definition.fetch("version", 1)}/#{path}" }, keys: {"version" => ->(*) {}})
      catalog = described_class.new(file: scenario_file("- { name: get_order, method: get, path: \"orders/:code\", version: 2 }\n"), types: [versioned])
      config = Scenarist.build do |each_config|
        each_config.use Scenarist::Http, transport: ->(*) {}
        each_config.use catalog
      end

      expect(load_scenario(config, "description: x\nsteps:\n  - get_order: { code: a }\n").steps.first.args).to eq("/v2/orders/a")
    end

    it "expands a step into the `graphql` step of its entry" do
      expect(steps("description: x\nsteps:\n  - cancel_order: { code: a }\n"))
        .to eq([["graphql", "mutation($input: Cancel!) { cancel(input: $input) }", {"variables" => {"input" => {"code" => "a"}}}, "cancel_order"]])
    end

    it "expands a step into the entry its pick chooses, without the options that only choose it" do
      expect(steps("description: x\nsteps:\n  - find_order: { code: a }\n  - find_order: { code: a }\n    through: graphql\n")).to eq([
        ["get", "orders/a", {}, "find_order"],
        ["graphql", "query($code: ID!) { order(code: $code) { status } }", {"variables" => {"code" => "a"}}, "find_order"]
      ])
    end

    it "takes the options of the step it stands for, except the ones its arguments fill" do
      expect { steps("description: x\nsteps:\n  - create_order: {}\n    body: {}\n") }
        .to raise_error(Scenarist::InvalidScenario, /`create_order` does not take \["body"\]/)
      expect { steps("description: x\nsteps:\n  - find_order: { code: a }\n    through: graphql\n    token: t\n") }
        .to raise_error(Scenarist::InvalidScenario, /`find_order` does not take \["token"\]/)
    end

    it "refuses a step that no entry fits, with the reason of the pick, and arguments that are not a hash" do
      expect { steps("description: x\nsteps:\n  - create_order: {}\n    through: graphql\n") }
        .to raise_error(Scenarist::InvalidScenario, /step 1 \(create_order\): `create_order` has no graphql entry/)
      expect { steps("description: x\nsteps:\n  - create_order: [a]\n") }
        .to raise_error(Scenarist::InvalidScenario, /`create_order` takes a hash of arguments/)
    end

    it "works with an entry type of the application" do
      say = Class.new do
        def name = :say

        def key = "say"

        def label = "a greeting"

        def keys = %w[say]

        def filled = []

        def target(_definition) = "value"

        def validate(definition, at) = (at.call("`say` takes a text") unless definition["say"].is_a?(String))

        def expand(_name, definition, args, step) = step.with(action: "value", args: {"text" => "#{definition["say"]} #{args["to"]}"})
      end.new
      catalog = described_class.new(file: scenario_file("- { name: greet, say: hello }\n"), types: [say])
      config = Scenarist.build do |each_config|
        each_config.use Scenarist::Standard
        each_config.use catalog
      end

      expect { run_scenario(config, "description: x\nsteps:\n  - greet: { to: ana }\n  - expect: { $greet: hello ana }\n") }.not_to raise_error
      expect { load_scenario(config, "description: x\nsteps:\n  - greet: { to: ana }\n    variables: {}\n") }
        .to raise_error(Scenarist::InvalidScenario, /`greet` does not take \["variables"\]/)
    end
  end
end
