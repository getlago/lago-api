# frozen_string_literal: true

require "scenarist/graphql"
require "scenarist/graphql/in_process"
require "scenarist/graphql/http_endpoint"

RSpec.describe Scenarist::GraphQL do
  let(:calls) { [] }
  let(:result) { {"data" => {"order" => {"status" => "open"}}} }
  let(:executor) do
    lambda do |_context, _step, query:, variables:|
      calls << [query, variables]
      result
    end
  end
  let(:config) do
    Scenarist.build do |each_config|
      each_config.use Scenarist::Standard
      each_config.use described_class, executor:
    end
  end

  def run(steps)
    runner = Scenarist::Runner.new(load_scenario(config, "description: x\nsetup:\n  id: { type: value, value: 7 }\nsteps:\n#{steps}"))
    runner.run
    runner.context.bindings.except("id")
  end

  it "runs the query as written with its resolved variables, and binds the value of the queried field" do
    bindings = run("  - graphql: \"query($id: ID!) { order(id: $id) { status } }\"\n    variables: { id: $id }\n")

    expect(calls).to eq([["query($id: ID!) { order(id: $id) { status } }", {"id" => 7}]])
    expect(bindings).to eq("graphql" => {"status" => "open"})
  end

  it "binds `data` for several fields, and the whole response with `raw`" do
    result["data"]["tenant"] = "acme"

    expect(run("  - graphql: q\n")).to eq("graphql" => {"order" => {"status" => "open"}, "tenant" => "acme"})
    expect(run("  - graphql: q\n    raw: true\n")).to eq("graphql" => result)
  end

  context "when the response has errors" do
    let(:result) { {"errors" => [{"message" => "no", "extensions" => {"status" => 403, "code" => "forbidden", "trace" => 1}}]} }

    it "fails a step without `error`, and compares the errors of the response with `error`" do
      expect { run("  - graphql: q\n") }.to raise_error(Scenarist::Failure, /\AGraphQL answered errors: \[{"message":"no"/)
      expect(run("  - graphql: q\n    error: [{ message: \"no\", extensions: { code: forbidden } }]\n")).to be_empty
    end

    it "compares them in the error shape of the application" do
      config = Scenarist.build do |each_config|
        each_config.use Scenarist::Standard
        each_config.use described_class, executor: executor, error: ->(errors) { errors.first["extensions"].slice("status", "code") }
      end
      runner = Scenarist::Runner.new(load_scenario(config, "description: x\nsteps:\n  - graphql: q\n    error: { status: 403, code: forbidden }\n"))

      expect { runner.run }.not_to raise_error
    end
  end

  it "fails a step that expected an error and got none" do
    expect { run("  - graphql: q\n    error: [{ message: \"no\" }]\n") }.to raise_error(Scenarist::Failure, /Actual:   nil/)
  end

  it "refuses a query that is not a text" do
    expect { run("  - graphql: { order: 1 }\n") }.to raise_error(Scenarist::InvalidScenario, /`graphql` takes a query/)
  end

  describe Scenarist::GraphQL::InProcess do
    it "executes the query on the schema, with the GraphQL context of the step" do
      schema = Class.new { def self.execute(query, variables:, context:) = {"data" => {"echo" => [query, variables, context]}} }
      executor = described_class.new(schema, context: ->(_run_context, step) { {user: step.options["user"]} })

      expect(executor.call(nil, Scenarist::Step.new(options: {"user" => "ana"}), query: "q", variables: {"a" => 1}))
        .to eq("data" => {"echo" => ["q", {"a" => 1}, {user: "ana"}]})
    end
  end

  describe Scenarist::GraphQL::HttpEndpoint do
    it "posts the query and its variables to the endpoint through the transport" do
      requests = []
      transport = lambda do |_context, request|
        requests << request
        Scenarist::Http::Response.new(status: 200, headers: {}, body: '{"data":{"ok":true}}')
      end
      executor = described_class.new(transport:, authenticate: ->(request, _context, _step) { request.headers["X-Token"] = "t" })

      expect(executor.call(nil, nil, query: "q", variables: {"a" => 1})).to eq("data" => {"ok" => true})
      expect(requests.first).to have_attributes(verb: "post", path: "/graphql", body: '{"query":"q","variables":{"a":1}}')
      expect(requests.first.headers).to include("X-Token" => "t")
    end
  end
end
