# frozen_string_literal: true

require "cgi"
require "json"

module Scenarist
  # HTTP steps: `get`, `post`, `put`, `patch` and `delete` take a path, and the options `body`, `params`
  # and `raw`. A reference inside the path is replaced by its value, escaped.
  #
  #   - post: orders
  #     body: { order: { code: $first.code } }
  #     expect: { status: open }
  #
  # What is specific to an application is given to the extension:
  # - `transport.call(context, request)` sends a Request and gives a Response (Http::Rack,
  #   Http::RailsSession, Http::NetHttp);
  # - `authenticate.(request, context, step)` adds what identifies the caller;
  # - `base_path` (a text, or a lambda of `(context, step)`) goes before a path that does not start with `/`;
  # - `unwrap.(body, context:, step:, request:)` gives the result of the step from the parsed body. By
  #   default it is the body. Http::Envelope reads it in an envelope such as `{ order: { ... } }`;
  # - `failure.(response)` says whether a response is an error: by default a status of 400 or more;
  # - `error.(response, body)` gives the shape of an error for the `error` option: by default
  #   `{ status:, body: }`.
  # A step without `error` whose response is an error fails.
  class Http
    VERBS = %w[get post put patch delete].freeze
    HEADERS = {"Content-Type" => "application/json", "Accept" => "application/json"}.freeze

    Request = Struct.new(:verb, :path, :headers, :body, keyword_init: true) do
      def to_s
        "#{verb.upcase} #{path}"
      end
    end
    Response = Struct.new(:status, :headers, :body, keyword_init: true) do
      def json?
        headers.any? { |name, value| name.to_s.casecmp?("content-type") && value.to_s.include?("json") }
      end
    end

    # Reads the result of a step in a parsed body: the value under the `response_root` that a catalog
    # entry or a builder gave the step. Without one it is the body, or with `single_key` the value under
    # the single key of the body (the keys of `ignore` do not count). `raw` on the step keeps the body whole.
    class Envelope
      def initialize(single_key: false, ignore: [])
        @single_key = single_key
        @ignore = ignore
      end

      def call(body, context:, step:, request:)
        raw = step.options["raw"]
        root = step.options["response_root"] unless raw
        return rooted(body, raw) unless root
        return body.fetch(root) if body.is_a?(Hash) && body.key?(root)

        context.abort("#{request} answered without `#{root}`: #{body.to_json}")
      end

      private

      def rooted(body, raw)
        return body if raw || !@single_key || !body.is_a?(Hash)

        rest = body.except(*@ignore)
        (rest.size == 1) ? rest.values.first : body
      end
    end

    FAILURE = ->(response) { response.status >= 400 }
    ERROR = ->(response, body) { {"status" => response.status, "body" => body} }

    def initialize(transport:, authenticate: nil, base_path: nil, unwrap: Envelope.new, failure: FAILURE, error: ERROR, headers: HEADERS)
      @transport = transport
      @authenticate = authenticate
      @base_path = base_path
      @unwrap = unwrap
      @failure = failure
      @error = error
      @headers = headers
    end

    def install(config)
      VERBS.each do |verb|
        config.action verb,
          tags: [:http],
          takes: %w[error expect body params raw],
          references: :path,
          validate: lambda { |step, at, _load|
            at.call("`#{verb}` takes a path") unless step.args.is_a?(String) && !step.args.empty?
            at.call("`params` takes a hash") if step.options.key?("params") && !step.options["params"].is_a?(Hash)
          },
          call: ->(context, step) { call(context, step) }
      end
      config.option "body"
      config.option "params"
      config.option "raw", shared: true
      config.conflict %w[error raw], "`raw` has no effect on an error"
      config.conflict %w[get body], "a GET sends no body: use `params`"
    end

    # Sends the request of a step. The hooks of `:request` run around it, with the request.
    def call(context, step)
      request = request(context, step)
      response = context.around(:request, request) { @transport.call(context, request) }
      body = parsed(response)
      message = "#{request} answered #{response.status}: #{response.body}"
      # A step that expects an error compares what was answered, error or not.
      return context.error(@error.call(response, body), message:) if @failure.call(response) || context.expects_error?(step)

      @unwrap.call(body, context:, step:, request: request.to_s)
    end

    # A query string with nested keys: `{ a: { b: [1, 2] } }` is `a[b][]=1&a[b][]=2`.
    def self.query(params, prefix = nil)
      case params
      when Hash
        params.sort_by { |key, _| key.to_s }.map { |key, value| query(value, prefix ? "#{prefix}[#{key}]" : key.to_s) }.reject(&:empty?).join("&")
      when Array then params.map { |value| query(value, "#{prefix}[]") }.join("&")
      else "#{CGI.escape(prefix.to_s)}=#{CGI.escape(params.to_s)}"
      end
    end

    private

    def request(context, step)
      options = step.options
      path = context.interpolate(step.args) { |value| CGI.escapeURIComponent(value) }
      path = "#{base_path(context, step)}#{path}" unless path.start_with?("/")
      # A query string written in the path is kept, and `params` are added to it.
      params = options["params"]
      path = "#{path}#{path.include?("?") ? "&" : "?"}#{self.class.query(params)}" if params.is_a?(Hash) && params.any?
      body = options["body"]
      request = Request.new(verb: step.action, path:, headers: @headers.dup,
        body: (step.action == "get" || body.nil?) ? nil : body.to_json)
      @authenticate&.call(request, context, step)
      request
    end

    def base_path(context, step)
      @base_path.respond_to?(:call) ? @base_path.call(context, step) : @base_path
    end

    def parsed(response)
      return response.body unless response.json?
      return {} if response.body.to_s.strip.empty?

      JSON.parse(response.body)
    end
  end
end
