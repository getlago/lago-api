# frozen_string_literal: true

require "scenarist/graphql"

RSpec.describe Scenarist::Catalog do
  let(:settings) do
    {variant: {key: "api_version", values: [1, 2],
               requested: ->(step, _load) { step.options["api_version"] }, default: ->(_step, load) { load.key("api_version") }},
     interface: ->(step, load, has_graphql) { step.options.fetch("via") { load.key("via") if has_graphql } },
     path: ->(path, entry) { entry["api_version"] ? "/v#{entry["api_version"]}/#{path}" : path },
     strip: %w[api_version via]}
  end
  let(:catalog) { described_class.new(file: scenario_file(""), **settings) }

  def entries(yaml, taken: [])
    catalog.load(scenario_file(yaml), taken:)
  end

  describe "#load" do
    it "keeps the HTTP entries and the GraphQL entry of one name" do
      loaded = entries("- { name: x, method: get, path: x }\n- { name: x, graphql: \"query { b }\" }\n")

      expect(loaded["x"].map(&:keys)).to eq([%w[name method path], %w[name graphql]])
    end

    it "reads the response under response_root, else root, or whole with raw_response" do
      loaded = entries(<<~YAML)
        - { name: rooted, method: post, path: x, root: order }
        - { name: response_rooted, method: post, path: x, root: line, response_root: order_line }
        - { name: whole, method: get, path: x, raw_response: true }
        - { name: plain, method: get, path: x }
      YAML

      expect(loaded.transform_values { |definitions| catalog.response_options(definitions.first) }).to eq(
        "rooted" => {"response_root" => "order"},
        "response_rooted" => {"response_root" => "order_line"},
        "whole" => {"raw" => true},
        "plain" => {}
      )
    end

    it "passes the arguments of a GraphQL entry under its `variable`" do
      loaded = entries("- { name: x, graphql: \"mutation($input: X!) { x(input: $input) }\", variable: input }\n")

      expect(catalog.graphql_variables(loaded["x"].first, {"code" => "a"})).to eq("input" => {"code" => "a"})
    end

    {
      "a hash of actions" => ["x: { method: get, path: x }\n", /the file must hold a list of actions/],
      "an action without a name" => ["- { method: get, path: x }\n", /action 1 must be a hash with a `name`/],
      "a name that is already an action" => ["- { name: post, method: post, path: x }\n", /`post`: is already an action or an option/],
      "an unknown method" => ["- { name: x, method: fetch, path: x }\n", /`x`: `method` must be one of get, post/],
      "a REST action without a path" => ["- { name: x, method: get }\n", /`x`: `path` takes a path/],
      "an unknown key" => [
        "- { name: x, method: get, path: x, body: {} }\n",
        /`x`: a REST action takes name, method, path, root, response_root, raw_response, api_version, default_params, not \["body"\]/
      ],
      "an unknown variant" => ["- { name: x, method: get, path: x, api_version: 3 }\n", /`x`: `api_version` must be one of 1, 2/],
      "a GraphQL action with a REST key" => [
        "- { name: x, graphql: \"query { x }\", path: x }\n", /`x`: a GraphQL action takes name, graphql, variable, default_params, not \["path"\]/
      ],
      "default params that are not references" => [
        "- { name: x, method: get, path: x, default_params: { a: plain } }\n", /`x`: `default_params` takes a hash of arguments, each a reference/
      ],
      "a response_root equal to root" => [
        "- { name: x, method: post, path: x, root: a, response_root: a }\n", /`x`: `response_root` is the same as `root`/
      ],
      "an empty response_root" => ["- { name: x, method: get, path: x, response_root: '' }\n", /`x`: `response_root` takes a key/],
      "a response_root with raw_response" => [
        "- { name: x, method: get, path: x, response_root: a, raw_response: true }\n", /`x`: `response_root` and `raw_response` cannot go together/
      ],
      "a raw_response that is not true" => ["- { name: x, method: get, path: x, raw_response: yes_please }\n", /`x`: `raw_response` takes true/],
      "a name defined twice for one variant" => [
        "- { name: x, method: get, path: x, api_version: 1 }\n- { name: x, method: get, path: y, api_version: 1 }\n",
        /`x` has more than one REST action: each needs its own `api_version`/
      ],
      "two GraphQL actions under one name" => [
        "- { name: x, graphql: \"query { a }\" }\n- { name: x, graphql: \"query { b }\" }\n", /`x` has more than one GraphQL action/
      ],
      "a name defined twice, once without a variant" => [
        "- { name: x, method: get, path: x }\n- { name: x, method: get, path: y, api_version: 2 }\n", /`x` has more than one REST action/
      ]
    }.each do |invalid, (yaml, message)|
      it "refuses #{invalid}" do
        expect { entries(yaml, taken: %w[post]) }.to raise_error(Scenarist::InvalidScenario, message)
      end
    end

    it "refuses two HTTP entries of one name when the configuration has no variant" do
      catalog = described_class.new(file: scenario_file(""))

      expect { catalog.load(scenario_file("- { name: x, method: get, path: x }\n- { name: x, method: get, path: y }\n")) }
        .to raise_error(Scenarist::InvalidScenario, /`x` has more than one REST action\z/)
    end
  end

  describe "the steps of its entries" do
    let(:file) do
      scenario_file(<<~YAML)
        - { name: create_order, method: post, path: orders, root: order, api_version: 1 }
        - { name: create_order, method: post, path: orders, root: order, response_root: created, api_version: 2 }
        - { name: get_order, method: get, path: "orders/:code", default_params: { code: $order.code } }
        - { name: get_order, graphql: "query($code: ID!) { order(code: $code) { status } }" }
        - { name: cancel_order, graphql: "mutation($input: Cancel!) { cancel(input: $input) }", variable: input }
      YAML
    end
    let(:config) do
      catalog_settings = settings
      catalog_file = file
      Scenarist.build do |each_config|
        each_config.use Scenarist::Standard
        each_config.use Scenarist::Http, transport: ->(*) {}
        each_config.use Scenarist::GraphQL, executor: ->(*) {}
        each_config.key "api_version", default: 1
        each_config.key "via"
        each_config.option "api_version", on: [:catalog_http]
        each_config.option "via", on: [:catalog]
        each_config.option "token", on: %i[http catalog_http]
        each_config.use described_class, file: catalog_file, **catalog_settings
      end
    end

    def steps(yaml)
      load_scenario(config, yaml).steps.map { |step| [step.action, step.args, step.options, step.name] }
    end

    it "expands a step into the HTTP step of its variant, with its arguments in the path, the body or the query" do
      expect(steps(<<~YAML)).to eq([
        description: x
        steps:
          - create_order: { code: a }
            as: order
          - create_order: { code: b }
            api_version: 2
            token: t
          - get_order: { expand: lines }
          - get_order: { code: a b }
      YAML
        ["post", "/v1/orders", {"response_root" => "order", "body" => {"order" => {"code" => "a"}}}, "order"],
        ["post", "/v2/orders", {"response_root" => "created", "token" => "t", "body" => {"order" => {"code" => "b"}}}, "create_order"],
        ["get", "orders/$order.code", {"params" => {"expand" => "lines"}}, "get_order"],
        ["get", "orders/a%20b", {}, "get_order"]
      ])
    end

    it "expands a step into the GraphQL step of its name, on the step or on the file" do
      query = "query($code: ID!) { order(code: $code) { status } }"

      expect(steps("description: x\nsteps:\n  - get_order: { code: a }\n    via: graphql\n  - cancel_order: { code: a }\n"))
        .to eq([["graphql", query, {"variables" => {"code" => "a"}}, "get_order"],
          ["graphql", "mutation($input: Cancel!) { cancel(input: $input) }", {"variables" => {"input" => {"code" => "a"}}}, "cancel_order"]])
      expect(steps("description: x\nvia: graphql\nsteps:\n  - get_order: { code: a }\n  - { get_order: { code: a }, via: rest }\n  - create_order: {}\n").map(&:first))
        .to eq(%w[graphql get post])
    end

    it "takes the options of the step it stands for, except the ones its arguments fill" do
      expect { steps("description: x\nsteps:\n  - create_order: {}\n    body: {}\n") }
        .to raise_error(Scenarist::InvalidScenario, /`create_order` does not take \["body"\]/)
      expect { steps("description: x\nsteps:\n  - get_order: { code: a }\n    via: graphql\n    token: t\n") }
        .to raise_error(Scenarist::InvalidScenario, /`get_order` does not take \["token"\]/)
    end

    it "refuses a step that no entry of its name serves" do
      expect { steps("description: x\nsteps:\n  - create_order: {}\n    via: graphql\n") }
        .to raise_error(Scenarist::InvalidScenario, /`create_order` has no GraphQL action/)
      expect { steps("description: x\nsteps:\n  - cancel_order: {}\n    via: rest\n") }
        .to raise_error(Scenarist::InvalidScenario, /`cancel_order` has no REST action/)
      expect { steps("description: x\napi_version: 3\nsteps:\n  - create_order: {}\n") }
        .to raise_error(Scenarist::InvalidScenario, /`create_order` has no action for api_version 3/)
      expect { steps("description: x\nsteps:\n  - create_order: [a]\n") }
        .to raise_error(Scenarist::InvalidScenario, /`create_order` takes a hash of arguments/)
    end
  end
end
