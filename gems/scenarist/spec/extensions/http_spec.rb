# frozen_string_literal: true

require "scenarist/http/net_http"
require "socket"

RSpec.describe Scenarist::Http do
  let(:requests) { [] }
  let(:response) { {status: 200, body: '{"order":{"code":"a"}}', type: "application/json"} }
  let(:transport) do
    lambda do |_context, request|
      requests << request
      described_class::Response.new(status: response[:status], headers: {"Content-Type" => response[:type]}, body: response[:body])
    end
  end
  let(:settings) { {} }
  let(:config) do
    Scenarist.build do |each_config|
      each_config.use Scenarist::Standard
      each_config.use described_class, transport:, **settings
    end
  end

  def run(steps, setup: "")
    runner = Scenarist::Runner.new(load_scenario(config, "description: x\n#{setup}steps:\n#{steps}"))
    runner.run
    runner.context.bindings
  end

  it "sends the body of a step as JSON, with the default headers, and binds the response" do
    bindings = run("  - post: /orders\n    body: { order: { code: a } }\n")

    expect(requests.first.to_h).to eq(verb: "post", path: "/orders", body: '{"order":{"code":"a"}}',
      headers: {"Content-Type" => "application/json", "Accept" => "application/json"})
    expect(bindings).to eq("post" => {"order" => {"code" => "a"}})
  end

  it "replaces the references of the path, escaped, and adds the params to its query string" do
    run("  - get: /orders/$code.value?page=1\n    params: { filter: { status: [open, $code.value] }, b: 1 }\n",
      setup: "setup:\n  code: { type: value, value: { value: a b/c } }\n")

    expect(requests.first.path).to eq("/orders/a%20b%2Fc?page=1&b=1&filter%5Bstatus%5D%5B%5D=open&filter%5Bstatus%5D%5B%5D=a+b%2Fc")
    expect(requests.first.body).to be_nil
  end

  context "with a base path and an authentication" do
    let(:settings) do
      {base_path: ->(_context, step) { "/api/#{step.options.fetch("raw", false) ? "raw" : "v1"}/" },
       authenticate: ->(request, context, _step) { request.headers["X-Token"] = context.bindings.fetch("token") }}
    end

    it "prefixes a relative path, and lets the authentication change the request" do
      run("  - get: orders\n  - get: /health\n    raw: true\n", setup: "setup:\n  token: { type: value, value: secret }\n")

      expect(requests.map(&:path)).to eq(["/api/v1/orders", "/health"])
      expect(requests.first.headers).to include("X-Token" => "secret")
    end
  end

  describe "the result of a step" do
    let(:response) { {status: 200, body: '{"orders":[1],"meta":{"count":1}}', type: "application/json; charset=utf-8"} }

    it "is the body" do
      expect(run("  - get: /orders\n")).to eq("get" => {"orders" => [1], "meta" => {"count" => 1}})
    end

    context "with an envelope" do
      let(:settings) { {unwrap: described_class::Envelope.new(single_key: true, ignore: %w[meta])} }

      it "is the body without its single key, the value under a root, or the whole body with `raw`" do
        expect(run("  - get: /orders\n")).to eq("get" => [1])
        expect(run("  - get: /orders\n    raw: true\n")).to eq("get" => {"orders" => [1], "meta" => {"count" => 1}})
        expect(described_class::Envelope.new.call({"a" => 1, "meta" => 2}, context: nil, request: "GET /x",
          step: Scenarist::Step.new(options: {"response_root" => "meta"}))).to eq(2)
        expect(described_class::Envelope.new.call({"a" => 1}, context: nil, request: "GET /x",
          step: Scenarist::Step.new(options: {}))).to eq({"a" => 1})
      end
    end

    it "fails when the response has no such root" do
      step = Scenarist::Step.new(options: {"response_root" => "order"})
      context = Scenarist::Context.new(Scenarist::Scenario.new(config:), host: nil)

      expect { described_class::Envelope.new.call({"orders" => []}, context:, step:, request: "GET /x") }
        .to raise_error(Scenarist::Failure, 'GET /x answered without `order`: {"orders":[]}')
    end

    it "is the text of a response that is not JSON, and an empty hash for an empty JSON response" do
      response.merge!(body: "pong", type: "text/plain")
      expect(run("  - get: /ping\n")).to eq("get" => "pong")

      response.merge!(body: "", type: "application/json")
      expect(run("  - get: /ping\n")).to eq("get" => {})
    end
  end

  describe "an error response" do
    let(:response) { {status: 422, body: '{"code":"invalid"}', type: "application/json"} }

    it "fails a step without `error`, and is compared with the `error` of a step as its status and its body" do
      expect { run("  - post: /orders\n") }.to raise_error(Scenarist::Failure, 'POST /orders answered 422: {"code":"invalid"}')
      expect(run("  - post: /orders\n    error: { status: 422, body: { code: invalid } }\n")).to be_empty
      expect { run("  - post: /orders\n    error: { body: { code: other } }\n") }
        .to raise_error(Scenarist::Failure, /Actual:   {"body" => {"code" => "invalid"}}/)
    end

    context "with the error shape of the application" do
      let(:settings) { {error: ->(each_response, body) { {"status" => each_response.status, "code" => body["code"]} }} }

      it "is compared in that shape" do
        expect(run("  - post: /orders\n    error: { status: 422, code: invalid }\n")).to be_empty
        expect { run("  - post: /orders\n    error: { code: other }\n") }.to raise_error(Scenarist::Failure, /Actual:   {"code" => "invalid"}/)
      end
    end

    context "with its own rule for what an error is" do
      let(:response) { {status: 200, body: '{"ok":false,"reason":"closed"}', type: "application/json"} }
      let(:settings) { {failure: ->(each_response) { each_response.body.include?('"ok":false') }} }

      it "fails a step without `error` on such a response" do
        expect { run("  - post: /orders\n") }.to raise_error(Scenarist::Failure, /POST \/orders answered 200/)
        expect(run("  - post: /orders\n    error: { body: { reason: closed } }\n")).to be_empty
      end
    end

    it "shows what was answered to a step that expected an error and got none" do
      response.merge!(status: 200, body: "{}")

      expect { run("  - post: /orders\n    error: { status: 422 }\n") }.to raise_error(Scenarist::Failure, /Actual:   {"status" => 200}/)
    end
  end

  it "runs the hooks of `:request` around the transport" do
    seen = []
    config = Scenarist.build do |each_config|
      each_config.use described_class, transport: transport
      each_config.hook(:request) do |_context, request, send_request|
        seen << request.to_s
        send_request.call.tap { |each_response| seen << each_response.status }
      end
    end
    Scenarist::Runner.run(load_scenario(config, "description: x\nsteps:\n  - delete: /orders/a\n"))

    expect(seen).to eq(["DELETE /orders/a", 200])
  end

  it "refuses a step without a path and params that are not a hash" do
    expect { run("  - get: 3\n") }.to raise_error(Scenarist::InvalidScenario, /step 1 \(get\): `get` takes a path/)
    expect { run("  - get: /x\n    params: a=1\n") }.to raise_error(Scenarist::InvalidScenario, /`params` takes a hash/)
  end

  describe "the body of a request" do
    it "is sent as written when it is a text, with the content type the step gives" do
      run("  - post: /notes\n    body: plain words\n  - put: /notes\n    body: \"<a/>\"\n    headers: { content-type: application/xml }\n")

      expect(requests.map(&:body)).to eq(["plain words", "<a/>"])
      expect(requests.map(&:headers)).to eq([
        {"Accept" => "application/json", "Content-Type" => "text/plain"},
        {"Accept" => "application/json", "content-type" => "application/xml"}
      ])
    end

    it "is URL-encoded with `form`" do
      run("  - post: /orders\n    form: { order: { code: a b, tags: [x, y] } }\n")

      expect(requests.first.body).to eq("order%5Bcode%5D=a+b&order%5Btags%5D%5B%5D=x&order%5Btags%5D%5B%5D=y")
      expect(requests.first.headers).to include("Content-Type" => "application/x-www-form-urlencoded")
    end

    it "is one of `body` and `form`, and never on a get" do
      expect { run("  - post: /x\n    body: {}\n    form: {}\n") }
        .to raise_error(Scenarist::InvalidScenario, /`body` and `form` cannot go together: a request has one body/)
      expect { run("  - get: /x\n    form: {}\n") }.to raise_error(Scenarist::InvalidScenario, /`get` and `form` cannot go together/)
      expect { run("  - post: /x\n    form: a=1\n") }.to raise_error(Scenarist::InvalidScenario, /`form` takes a hash/)
    end
  end

  describe "the headers of a step" do
    let(:settings) { {authenticate: ->(request, _context, _step) { request.headers["Authorization"] = "Bearer good" }} }

    it "go over the default ones and over the authentication, with their references resolved" do
      run("  - get: /orders\n    headers: { X-Trace: $trace, authorization: Bearer other, Accept: text/csv }\n",
        setup: "setup:\n  trace: { type: value, value: t1 }\n")

      expect(requests.first.headers).to eq("Content-Type" => "application/json", "X-Trace" => "t1", "authorization" => "Bearer other", "Accept" => "text/csv")
      expect { run("  - get: /orders\n    headers: [a]\n") }.to raise_error(Scenarist::InvalidScenario, /`headers` takes a hash/)
    end
  end

  describe "the expected status of a step" do
    it "passes when the response has it, and fails with the response when it has another" do
      response[:status] = 201

      expect(run("  - post: /orders\n    status: 201\n")).to eq("post" => {"order" => {"code" => "a"}})
      expect(run("  - post: /orders\n    status: { ~not: 200 }\n")).to eq("post" => {"order" => {"code" => "a"}})
      expect { run("  - post: /orders\n    status: 200\n") }
        .to raise_error(Scenarist::Failure, "POST /orders answered 201: {\"order\":{\"code\":\"a\"}}\nExpected status: 200")
    end

    it "accepts an error response with that status, and binds its body" do
      response.merge!(status: 404, body: '{"code":"not_found"}')

      expect(run("  - get: /orders/x\n    status: 404\n    expect: { code: not_found }\n")).to eq("get" => {"code" => "not_found"})
      expect { run("  - get: /orders/x\n    status: 200\n") }.to raise_error(Scenarist::Failure, /answered 404: .*\nExpected status: 200/)
      expect(run("  - get: /orders/x\n    status: 404\n    error: { body: { code: not_found } }\n")).to be_empty
    end

    it "takes a status code or a matcher" do
      expect { run("  - get: /x\n    status: ok\n") }.to raise_error(Scenarist::InvalidScenario, /`status` takes a status code or a matcher/)
      expect { run("  - get: /x\n    status: { ~nope: 1 }\n") }.to raise_error(Scenarist::InvalidScenario, /`~nope` must be one of/)
    end
  end

  describe Scenarist::Http::Rack do
    it "sends the request to a Rack application, with its headers and its body" do
      app = ->(env) { [201, {"content-type" => "text/plain"}, ["#{env["REQUEST_METHOD"]} #{env["PATH_INFO"]} #{env["HTTP_X_TOKEN"]} #{env["CONTENT_TYPE"]} #{env["rack.input"].read}"]] }
      request = Scenarist::Http::Request.new(verb: "put", path: "/a", headers: {"X-Token" => "t", "Content-Type" => "text/x"}, body: "hi")

      expect(described_class.new(app).call(nil, request).to_h)
        .to eq(status: 201, headers: {"content-type" => "text/plain"}, body: "PUT /a t text/x hi")
    end
  end

  describe Scenarist::Http::NetHttp do
    it "sends the request to a running server" do
      server = TCPServer.new("127.0.0.1", 0)
      received = +""
      thread = Thread.new do
        client = server.accept
        received << client.readpartial(4096)
        client.write("HTTP/1.1 202 Accepted\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")
        client.close
      end
      request = Scenarist::Http::Request.new(verb: "post", path: "/orders?a=1", headers: {"X-Token" => "t"}, body: "{}")
      response = described_class.new("http://127.0.0.1:#{server.addr[1]}").call(nil, request)
      thread.join

      expect(response).to have_attributes(status: 202, body: "{}")
      expect(response).to be_json
      expect(received).to start_with("POST /orders?a=1 HTTP/1.1").and include("X-Token: t")
    ensure
      server&.close
    end
  end
end
