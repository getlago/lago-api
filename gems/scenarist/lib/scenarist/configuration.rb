# frozen_string_literal: true

module Scenarist
  # The vocabulary of a set of scenario files: what extensions registered. An extension is an object with
  # `install(configuration)`. The core reads every action, option, key, matcher, resolver, normalizer, hook
  # and policy from here.
  class Configuration
    Action = Struct.new(:name, :owner, :tags, :binds, :args, :defaults, :takes, :references, :expand, :validate,
      :call, keyword_init: true)
    Option = Struct.new(:name, :owner, :on, :shared, :in_setup, :resolve, :expects_error, :validate, :apply,
      :before, :after, keyword_init: true)
    Key = Struct.new(:name, :owner, :scopes, :merge, :default, :validate, :binds, :metadata, :prelude,
      keyword_init: true)
    Matcher = Struct.new(:name, :owner, :with, :container, :validate, :project, keyword_init: true)
    Format = Struct.new(:name, :owner, :pattern, keyword_init: true)
    Resolver = Struct.new(:name, :owner, :validate, :resolve, keyword_init: true)
    Kind = Struct.new(:name, :owner, :translate, keyword_init: true)

    HOOKS = %i[before_scenario after_setup before_step after_action after_step after_scenario].freeze

    attr_reader :name, :root, :pattern, :cache, :actions, :options, :keys, :matchers, :formats, :resolvers, :kinds,
      :conflicts, :normalizers, :extensions
    attr_accessor :adapter, :tags
    attr_writer :kind_required

    def initialize(name, root: nil, pattern: "**/*.yml", cache: nil)
      @name = name
      @root = root
      @pattern = pattern
      @cache = cache.is_a?(Hash) ? Cache.new(**cache) : cache
      @actions = Registry.new("action")
      @options = Registry.new("option")
      @keys = Registry.new("key")
      @matchers = Registry.new("matcher")
      @formats = Registry.new("format")
      @resolvers = Registry.new("resolver")
      @kinds = Registry.new("kind")
      @conflicts = {}
      @normalizers = []
      @policies = {source: [], data: []}
      @hooks = {}
      @extensions = []
      @owners = []
      @adapter = Adapters::Plain.new
      @tags = [:scenario]
      @kind_required = false
      @allowed = {}
    end

    # Installs an extension: an instance, or a class built with the settings.
    def use(extension, **settings)
      instance = extension.is_a?(Class) ? extension.new(**settings) : extension
      unless instance.respond_to?(:install)
        raise ConfigurationError, "#{instance.inspect} is not an extension: it has no `install(configuration)`"
      end

      @owners.push(instance.respond_to?(:extension_name) ? instance.extension_name : instance.class.name)
      instance.install(self)
      @extensions << instance
      instance
    ensure
      @owners.pop
    end

    # The installed extension of a class, for an extension built on another one.
    def extension(klass)
      @extensions.find { |extension| extension.is_a?(klass) }
    end

    ### What an extension registers

    # An action: the one key of a step that says what it does.
    # - `binds`: true binds the result under the action name, :explicit only under a name the step gives,
    #   false never.
    # - `args: :hash` takes a hash of attributes, merged over `defaults.(name)`.
    # - `takes`: the options it accepts, next to the ones that attach themselves with `on`.
    # - `references`: where its argument holds references. :values (the default) reads every string that
    #   starts with `$` and gives the action the resolved argument. :path reads them inside a text, :none
    #   nowhere, and a lambda gives them; these three give the action its argument as written.
    # - `expand.(step, load)` rewrites the step at load time; `validate.(step, at, load)` refuses it;
    #   `call.(context, step)` runs it and gives its result.
    # `tags` and `takes` can be lambdas of `(step, load)`.
    def action(name, call:, tags: [], binds: true, args: nil, defaults: nil, takes: [], references: :values, expand: nil,
      validate: nil)
      @actions.register(Action.new(name:, owner:, tags:, binds:, args:, defaults:, takes:, references:, expand:,
        validate:, call:))
    end

    # A step option: a key next to the action.
    # - `on`: the actions it attaches to, by name or tag; :all; or a lambda of the action.
    # - `in_setup`: true makes it an option of a `setup` resource too, where a key is an attribute by
    #   default. A text refuses it there with that message.
    # - `resolve`: :before (the default) resolves its value before the action, :after once the action has
    #   run, false never.
    # - `expects_error`: the step expects its action to answer an error, which `after` receives.
    # - `validate.(step, value, at, load)` at load time; `apply.(step, value)` rewrites the step at load
    #   time; `before.(context, step, value)` and `after.(context, step, value, outcome)` run around the action.
    # `shared: true` lets several extensions declare the same option: the first declaration is kept.
    def option(name, on: [], shared: false, in_setup: false, resolve: :before, expects_error: false, validate: nil,
      apply: nil, before: nil, after: nil)
      existing = @options[name]
      return existing if existing&.shared && shared

      @options.register(Option.new(name:, owner:, on:, shared:, in_setup:, resolve:, expects_error:, validate:,
        apply:, before:, after:))
    end

    # Keys of a step, its action or its options, that cannot go together, with the reason.
    def conflict(keys, reason)
      @conflicts[keys] ||= reason
    end

    # A key of the file, and of a test when `scopes` has :test.
    # - `merge`: how the value of a test combines with the one of the file. :override takes the one of the
    #   test when it has the key, :merge merges two hashes.
    # - `validate.(value, at)`; `binds.(value)` gives the names bound before the first step;
    #   `metadata.(value)` gives metadata for the example; `prelude.(value)` gives steps
    #   (`{action:, args:, label:}`) that run before the setup.
    def key(name, scopes: %i[file test], merge: :override, default: nil, validate: nil, binds: nil, metadata: nil,
      prelude: nil)
      @keys.register(Key.new(name:, owner:, scopes:, merge:, default:, validate:, binds:, metadata:, prelude:))
    end

    # A setup builder: an action that takes a hash of attributes over defaults computed from its name.
    def builder(name, call:, defaults: nil, tags: [], **settings)
      action(name, call:, defaults:, args: :hash, tags: [:builder, *tags], **settings)
    end

    # A matcher: a hash with the one key `name` (and optionally the keys of `with`) in an expected value.
    # `project.(actual, expected, matching)` gives `expected` when the actual value matches, else a value
    # to show in the failure. `container: true` says its value holds expected values, so `~exact`-like
    # matchers go inside. `validate.(expected, at, matching)` runs at load time.
    def matcher(name, project:, with: [], container: false, validate: nil)
      @matchers.register(Matcher.new(name:, owner:, with:, container:, validate:, project:))
    end

    def format(name, pattern)
      @formats.register(Format.new(name:, owner:, pattern:))
    end

    # A value resolver: a string value that starts with `prefix` is replaced by `resolve.(value, context)`
    # when the step runs. `validate.(value, at)` runs at load time. `$` belongs to the core.
    def resolver(prefix, resolve:, validate: nil)
      raise ConfigurationError, "resolver `$` belongs to the core" if prefix == "$"

      @resolvers.register(Resolver.new(name: prefix, owner:, validate:, resolve:))
    end

    # A value normalizer: a value of `type` is replaced by the block's result before a reference path is
    # read in it and before it is matched.
    def normalize(type, &block)
      @normalizers << [type, block]
    end

    # A named kind of file, for `kind:`. A file without `kind` is in the default schema. Another schema
    # gives `translate.(data)`, which maps its content to the default schema.
    def kind(name, translate: nil)
      @kinds.register(Kind.new(name:, owner:, translate:))
    end

    # A rule on the whole file. `stage: :source` runs before the file is parsed, with `(file, invalid)`;
    # `stage: :data` after the core has validated its keys, with `(data, invalid)`.
    def policy(stage: :data, &block)
      @policies.fetch(stage) << block
    end

    # Hooks run in registration order. The core runs HOOKS; an extension can run its own with
    # `context.run_hooks` and `context.around`.
    def hook(event, &block)
      (@hooks[event] ||= []) << block
    end

    HOOKS.each do |event|
      define_method(event) { |&block| hook(event, &block) }
    end

    ### What the core reads

    def kind_required?
      @kind_required
    end

    def hooks(event)
      @hooks.fetch(event, [])
    end

    def policies(stage)
      @policies.fetch(stage)
    end

    # The options a step of this action can take. The answer depends on the action, its tags and what it
    # takes, and the loader asks for every step: it is computed once for each of them.
    def allowed_options(action, step, load)
      tags = value_of(action.tags, step, load)
      takes = value_of(action.takes, step, load)
      @allowed[[action.name, tags, takes]] ||=
        options.select { |option| takes.include?(option.name) || attached?(option, action, tags) }.map(&:name).freeze
    end

    def owns?(file)
      return false unless root

      path = File.expand_path(file)
      path.start_with?("#{root}/") &&
        File.fnmatch?(pattern, path.delete_prefix("#{root}/"), File::FNM_PATHNAME | File::FNM_EXTGLOB)
    end

    def suffix
      File.extname(pattern)
    end

    def loader
      @loader ||= Loader.new(self)
    end

    def load(file, test: nil)
      loader.load(file, test:)
    end

    def load_all(file)
      loader.load_all(file)
    end

    # Called once the extensions are installed: nothing registers after it.
    def finish
      [@actions, @options, @keys, @matchers, @formats, @resolvers, @kinds, @conflicts, @normalizers, @extensions].each(&:freeze)
      @policies.each_value(&:freeze)
      @hooks.each_value(&:freeze)
      @hooks.freeze
      self
    end

    private

    def owner
      @owners.last || "the configuration"
    end

    def attached?(option, action, tags)
      case option.on
      when :all then true
      when Proc then option.on.call(action)
      else Array(option.on).any? { |target| target == action.name || tags.include?(target) }
      end
    end

    def value_of(value, step, load)
      value.respond_to?(:call) ? value.call(step, load) : value
    end
  end
end
