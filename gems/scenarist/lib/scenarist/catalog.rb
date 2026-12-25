# frozen_string_literal: true

require "yaml"

module Scenarist
  # Named actions loaded from a YAML file. Each entry names a step, and a step that uses the name
  # becomes, when the file is loaded, the plain step it stands for.
  #
  #   - { name: create_order, method: post, path: orders, root: order }
  #   - { name: get_order, method: get, path: "orders/:id" }
  #
  # The catalog knows no kind of step. `types` lists the entry types it accepts: each one recognizes
  # its entries by a key, validates them and expands a step (Catalog::HttpEntry reads `method`,
  # Catalog::GraphQLEntry reads `graphql`). An entry type is an object with:
  # - `name` (its steps get the tag `:catalog_<name>`), `key`, `label` (for messages) and `keys`;
  # - `validate(definition, at)`;
  # - `target(definition)`, the action its steps become, and `filled`, the options of that action
  #   that the arguments fill;
  # - `expand(name, definition, args, step)`, which gives the plain step.
  #
  # Any entry takes `default_params`: arguments, each a reference such as `$order.id`, that a step gets
  # when it leaves them out and their resource is bound before it.
  #
  # A name has one entry, unless the configuration gives `pick`, which chooses the entry of a step:
  # - `pick.call(name, entries, step, load)` gives one of the entries, or raises an ArgumentError that
  #   says why none fits;
  # - `pick.validate(name, entries, invalid)`, when it has one, refuses a set of entries.
  # `strip` lists the options that only choose an entry, and are removed from the expanded step.
  class Catalog
    # A default param is a reference to a bound value: `$order.id`.
    DEFAULT_PARAM = /\A\$([a-z_][a-z0-9_]*)(\.[a-z0-9_.]+)?\z/

    attr_reader :file, :entries

    def initialize(file:, types:, pick: nil, strip: [])
      @file = file
      @types = types
      @pick = pick
      @strip = strip
    end

    def install(config)
      @entries = load(@file, taken: config.actions.names + config.options.names)
      @entries.each_key do |name|
        config.action name,
          tags: ->(step, load) { tags(name, step, load) },
          takes: ->(step, load) { target_options(name, step, load) },
          expand: ->(step, load) { expand(name, step, load) },
          call: ->(_context, step) { raise Error, "`#{step.action}` is expanded at load time" }
      end
    end

    # The entries of a file by name. `taken` lists the names an entry cannot have.
    def load(file, taken: [])
      data = YAML.safe_load_file(file) || []
      invalid = ->(message) { raise InvalidScenario, "#{file}: #{message}" }
      invalid.call("the file must hold a list of actions") unless data.is_a?(Array)
      data.each_with_index { |definition, index| validate(definition, index, taken, invalid) }
      entries = data.group_by { |definition| definition["name"] }
      entries.each { |name, definitions| validate_group(name, definitions, invalid) }
      entries.transform_values(&:freeze).freeze
    end

    # The entry type of an entry: the first one whose key the entry has.
    def type_of(definition)
      @types.find { |type| definition.key?(type.key) }
    end

    # The entry `name` for a step. An ArgumentError says why none fits.
    def entry(name, step, load)
      definitions = @entries.fetch(name)
      @pick ? @pick.call(name, definitions, step, load) : definitions.first
    end

    # The plain step that the step `name: args` stands for. An ArgumentError names what is wrong.
    def expand(name, step, load)
      definition = entry(name, step, load)
      args = with_default_params(definition, step.args, load.bound)
      args = {} if args.nil?
      raise ArgumentError, "`#{name}` takes a hash of arguments" unless args.is_a?(Hash)

      type_of(definition).expand(name, definition, args, step.with(options: step.options.except(*@strip)))
    end

    private

    # The entry of a step, or nil when none fits: the expansion then says why.
    def entry_or_nil(name, step, load)
      entry(name, step, load)
    rescue ArgumentError
      nil
    end

    def tags(name, step, load)
      definition = entry_or_nil(name, step, load)
      definition ? [:catalog, :"catalog_#{type_of(definition).name}"] : [:catalog]
    end

    # A step of an entry takes the options of the step it stands for, except the ones its arguments fill.
    def target_options(name, step, load)
      definition = entry_or_nil(name, step, load)
      return load.config.options.names unless definition

      type = type_of(definition)
      action = load.config.actions[type.target(definition)]
      action ? load.config.allowed_options(action, step, load) - type.filled : []
    end

    # The arguments of a step, with each default param it leaves out whose resource is bound before it.
    def with_default_params(definition, args, bound)
      return args unless args.nil? || args.is_a?(Hash)

      added = definition.fetch("default_params", {}).reject do |key, reference|
        args&.key?(key) || !bound.include?(reference[DEFAULT_PARAM, 1])
      end
      added.empty? ? args : (args || {}).merge(added)
    end

    def validate(definition, index, taken, invalid)
      invalid.call("action #{index + 1} must be a hash with a `name`") unless definition.is_a?(Hash) && definition["name"].is_a?(String)
      name = definition["name"]
      at = ->(message) { invalid.call("`#{name}`: #{message}") }
      at.call("is already an action or an option") if taken.include?(name)
      validate_default_params(definition, at) if definition.key?("default_params")
      type = type_of(definition)
      at.call("an action has one of #{@types.map(&:key).join(", ")}") unless type
      keys = ["name", *type.keys, "default_params"]
      unknown = definition.keys - keys
      at.call("#{type.label} takes #{keys.join(", ")}, not #{unknown}") if unknown.any?
      type.validate(definition, at)
    end

    def validate_default_params(definition, at)
      defaults = definition["default_params"]
      return if defaults.is_a?(Hash) && defaults.any? && defaults.values.all? { |value| value.is_a?(String) && DEFAULT_PARAM.match?(value) }

      at.call("`default_params` takes a hash of arguments, each a reference such as `$order.id`")
    end

    def validate_group(name, definitions, invalid)
      if @pick
        @pick.validate(name, definitions, invalid) if @pick.respond_to?(:validate)
      elsif definitions.size > 1
        invalid.call("`#{name}` has more than one entry: the catalog needs a `pick` to choose one")
      end
    end
  end
end
