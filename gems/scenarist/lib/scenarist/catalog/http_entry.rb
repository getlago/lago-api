# frozen_string_literal: true

require "cgi"

module Scenarist
  class Catalog
    # Catalog entries that stand for an HTTP step.
    #
    #   - { name: create_order, method: post, path: orders, root: order }
    #   - { name: get_order, method: get, path: "orders/:id", response_root: order }
    #
    # `:name` in the path takes the argument `name` of the step. The other arguments become the body,
    # under `root` when it is given, or the query string of a `get` or `delete`. The step reads its
    # result under `response_root`, else under `root`, and `raw_response: true` keeps the whole body
    # (see Http::Envelope).
    # - `keys` adds keys to the entries: `{ "version" => ->(value, at) {} }` validates each of them;
    # - `path.(path, definition)` rewrites the path of an entry;
    # - `label` names an entry in messages.
    class HttpEntry
      KEYS = %w[method path root response_root raw_response].freeze
      VERBS = %w[get post put patch delete].freeze
      # `:name` in a path takes the argument `name` of the step.
      PATH_PARAM = /:([a-z_][a-z0-9_]*)/

      attr_reader :label

      def initialize(label: "an HTTP action", keys: {}, path: nil)
        @label = label
        @extra = keys
        @path = path || ->(path, _definition) { path }
      end

      def name
        :http
      end

      def key
        "method"
      end

      def keys
        KEYS + @extra.keys
      end

      def filled
        %w[body form params]
      end

      def target(definition)
        definition["method"]
      end

      def validate(definition, at)
        at.call("`method` must be one of #{VERBS.join(", ")}") unless VERBS.include?(definition["method"])
        at.call("`path` takes a path") unless definition["path"].is_a?(String) && !definition["path"].empty?
        @extra.each { |key, validate| validate.call(definition[key], at) if definition.key?(key) }
        return at.call("`raw_response` takes true") if definition.key?("raw_response") && definition["raw_response"] != true
        return unless definition.key?("response_root")

        at.call("`response_root` takes a key") unless definition["response_root"].is_a?(String) && !definition["response_root"].empty?
        at.call("`response_root` is the same as `root`: leave it out") if definition["response_root"] == definition["root"]
        at.call("`response_root` and `raw_response` cannot go together") if definition.key?("raw_response")
      end

      def expand(name, definition, args, step)
        path, rest = expand_path(name, definition, args)
        key = %w[get delete].include?(definition["method"]) ? "params" : "body"
        payload = definition["root"] ? {definition["root"] => rest} : rest
        options = response_options(definition).merge(step.options)
        options = options.merge(key => payload) unless key == "params" && rest.empty?
        step.with(action: definition["method"], args: path, options:)
      end

      # How the step reads the response: `raw` keeps the whole body, `response_root` the value under that
      # key. The `raw` option of the step wins over both.
      def response_options(definition)
        return {"raw" => true} if definition["raw_response"]

        root = definition.fetch("response_root", definition["root"])
        root ? {"response_root" => root} : {}
      end

      private

      def expand_path(name, definition, args)
        used = []
        path = definition["path"].gsub(PATH_PARAM) do
          param = Regexp.last_match(1)
          raise ArgumentError, "`#{name}` needs `#{param}` for its path" unless args.key?(param)

          used << param
          value = args[param].to_s
          value.start_with?("$") ? value : CGI.escapeURIComponent(value)
        end
        [@path.call(path, definition), args.except(*used)]
      end
    end
  end
end
