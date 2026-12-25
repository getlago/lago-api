# frozen_string_literal: true

module Scenarist
  # The vocabulary that needs the Ruby standard library only:
  # - the options `as` (the name a result is bound under), `expect` (compares the result of its step),
  #   `because` (explains an `expect`, and is printed when it fails) and `error` (the step answers an error);
  # - the actions `value` (binds a value or a text) and `expect` (compares bound values);
  # - the matchers `~unordered`, `~exact`, `~not`, `~format`, `~time`, `~decimal`, `~json` and `~length`;
  # - the formats `uuid`, `timestamp`, `timestamp_usec` and `date`.
  # A configuration that wants another vocabulary leaves it out.
  class Standard
    ERROR_KEYS = %w[status code details].freeze
    FORMATS = {
      "uuid" => /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/,
      "timestamp" => /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/,
      "timestamp_usec" => /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z\z/,
      "date" => /\A\d{4}-\d{2}-\d{2}\z/
    }.freeze

    def install(config)
      install_options(config)
      install_actions(config)
      install_matchers(config)
      FORMATS.each { |name, pattern| config.format(name, pattern) }
    end

    private

    def install_options(config)
      config.option "as",
        on: ->(action) { action.binds != false },
        in_setup: "a `setup` resource is bound under its name, without `as`",
        resolve: false,
        apply: ->(step, name) { step.with(name:, options: step.options.except("as")) }
      config.option "expect",
        resolve: :after,
        validate: ->(_step, expected, at, load) { Matching.new(load.config).validate(expected, at) },
        after: lambda { |context, step, expected, outcome|
          context.match("The result of #{step.label}", outcome.value, expected, because: step.options["because"]&.strip)
        }
      config.option "because",
        on: :all,
        resolve: false,
        validate: lambda { |step, reason, at, _load|
          at.call("`because` takes a text") unless reason.is_a?(String)
          at.call("`because` explains an `expect`: add one") unless step.options.key?("expect")
        }
      config.option "error",
        in_setup: true,
        expects_error: true,
        validate: lambda { |_step, error, at, _load|
          at.call("`error` takes #{ERROR_KEYS.join(", ")}") unless error.is_a?(Hash) && error.any? && (error.keys - ERROR_KEYS).empty?
        },
        after: method(:match_error)
      config.conflict %w[error expect], "`error` checks the response, and the step gives no result to `expect`"
      config.conflict %w[error as], "a step that answers an error binds nothing"
    end

    # The error of the step has the expected values, and exactly the expected details.
    def match_error(context, _step, expected, outcome)
      expected = context.plain(expected)
      expected = expected.merge("details" => {"~exact" => expected["details"]}) if expected.key?("details")
      projected = context.matching.project(context.plain(outcome.error || {}), expected)
      return if projected == expected

      context.fail("the error does not match.\nExpected: #{expected.inspect}\nActual:   #{projected.inspect}",
        expected:, actual: projected)
    end

    def install_actions(config)
      config.action "value",
        references: ->(args) { args.key?("text") ? References.in_text(args["text"]) : References.full(args) },
        validate: lambda { |step, at, _load|
          args = step.args
          at.call("`value` takes `value:` or `text:`") unless args.is_a?(Hash) && args.keys.size == 1 && %w[value text].include?(args.keys.first)
        },
        call: lambda { |context, step|
          step.args.key?("text") ? context.interpolate(step.args["text"]) : context.resolve(step.args.fetch("value"))
        }
      config.action "expect",
        binds: :explicit,
        references: ->(args) { args.keys + References.full(args.values) },
        validate: lambda { |step, at, load|
          args = step.args
          at.call("`expect` takes a hash of `$reference: expected value`") unless args.is_a?(Hash) && args.any?
          args.each_key { |key| at.call("`#{key}` is not a reference") unless REFERENCE.match?(key.to_s) }
          Matching.new(load.config).validate(args, at)
        },
        call: lambda { |context, step|
          step.args.each { |reference, expected| context.match(reference, context.dereference(reference), context.resolve(expected)) }
          nil
        }
    end

    def install_matchers(config)
      config.matcher "~unordered", container: true, project: method(:project_unordered),
        validate: ->(expected, at, _matching) { at.call("`~unordered` takes a list") unless expected["~unordered"].is_a?(Array) }
      config.matcher "~exact", project: method(:project_exact)
      config.matcher "~not", project: ->(actual, expected, _matching) { (actual == expected["~not"]) ? actual : expected }
      config.matcher "~format",
        validate: lambda { |expected, at, matching|
          formats = matching.config.formats
          at.call("unknown format `#{expected["~format"]}`, one of #{formats.names.join(", ")}") unless formats.key?(expected["~format"])
        },
        project: lambda { |actual, expected, matching|
          matching.config.formats[expected["~format"]].pattern.match?(actual.to_s) ? expected : actual
        }
      config.matcher "~time", project: ->(actual, expected, _matching) { same_time?(actual, expected["~time"]) ? expected : actual }
      config.matcher "~decimal", project: ->(actual, expected, _matching) { same_decimal?(actual, expected["~decimal"]) ? expected : actual }
      config.matcher "~json", container: true, project: method(:project_json)
      config.matcher "~length", with: ["~match"], container: true, project: method(:project_length),
        validate: lambda { |expected, at, _matching|
          at.call("`~length` takes a number of items, 0 or more") unless expected["~length"].is_a?(Integer) && expected["~length"] >= 0
        }
    end

    def project_exact(actual, expected, matching)
      keys = expected["~exact"]
      unless keys.is_a?(Hash)
        exact = exact_hashes(keys, matching)
        projected = matching.project(actual, exact)
        return (projected == exact) ? expected : projected
      end
      return actual unless actual.is_a?(Hash)

      keys = keys.transform_values { |value| exact_hashes(value, matching) }
      projected = actual.to_h { |key, value| [key, keys.key?(key) ? matching.project(value, keys[key]) : value] }
      keys.each_key { |key| projected[key] = MISSING unless actual.key?(key) }
      (projected == keys) ? expected : projected
    end

    # Every hash under `~exact` is exact too, inside a matcher that holds expected values included.
    def exact_hashes(value, matching)
      case value
      when Hash
        matcher = matching.matcher_for(value)
        if matcher&.container
          value.transform_values { |each_value| exact_hashes(each_value, matching) }
        elsif matcher
          value
        else
          {"~exact" => value}
        end
      when Array then value.map { |item| exact_hashes(item, matching) }
      else value
      end
    end

    # A list of `~length` items, which as a whole matches `~match` when it is given.
    def project_length(actual, expected, matching)
      return actual unless actual.is_a?(Array)

      projected = {"~length" => actual.size}
      projected["~match"] = matching.project(actual, expected["~match"]) if expected.key?("~match")
      (projected == expected) ? expected : projected
    end

    def project_unordered(actual, expected, matching)
      items = expected["~unordered"]
      return actual unless actual.is_a?(Array)

      remaining = actual.dup
      matched = items.all? do |item|
        index = remaining.index { |candidate| matching.match?(candidate, item) }
        index && remaining.delete_at(index).then { true }
      end
      return expected if matched && remaining.empty?

      actual.map { |item| matching.project(item, items.first) }
    end

    def project_json(actual, expected, matching)
      parsed = begin
        JSON.parse(actual) if actual.is_a?(String)
      rescue JSON::ParserError
        nil
      end
      return actual if parsed.nil?

      projected = matching.project(parsed, expected["~json"])
      (projected == expected["~json"]) ? expected : projected
    end

    def same_decimal?(actual, expected)
      actual_value = decimal(actual)
      !actual_value.nil? && actual_value == decimal(expected)
    end

    # Any number as a Rational, by its text: a BigDecimal is a number without being named here.
    def decimal(value)
      case value
      when Rational, Integer then Rational(value)
      when Numeric, String then Rational(value.to_s)
      end
    rescue ArgumentError, ZeroDivisionError
      nil
    end

    # To the second: a time written from a running clock is some milliseconds late.
    def same_time?(actual, expected)
      Time.iso8601(actual.to_s).to_i == Time.iso8601(expected.to_s).to_i
    rescue ArgumentError
      false
    end
  end
end
