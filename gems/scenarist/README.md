# Scenarist

Scenarist runs test scenarios written in YAML. A file describes one or several examples as a `setup` of named resources and a list of `steps`, each with its expected result. Scenarist turns the file into examples of a test framework.

The core knows no action, option or matcher of its own. It owns the file model, the step pipeline, the references, the matcher engine and the canary mechanism. Everything else is an extension registered in a configuration: HTTP calls, GraphQL, jobs, time, recorded calls, builders and the vocabulary of the application under test.

```yaml
# orders.yml
description: creates and ships an order
setup:
  first: { type: order, quantity: 2 }
steps:
  - get: orders/$first.code
    expect: { code: first, status: open }
  - ship_order: first
    expect: { status: shipped }
  - notifications:
    expect: [{ event: order.shipped, order: { code: first } }]
```

`spec/sample` is a complete setup of a team that uses the library for its own Rack application. Every example of this document comes from it.

## Contents

- [Setting up](#setting-up)
- [The file format](#the-file-format)
- [The standard vocabulary](#the-standard-vocabulary)
- [The extensions shipped with the library](#the-extensions-shipped-with-the-library)
- [Writing an extension](#writing-an-extension)
- [Canaries](#canaries)
- [Load errors](#load-errors)
- [Load time](#load-time)
- [Development](#development)

## Setting up

A configuration holds the vocabulary of the scenario files of one directory. Extensions are installed in order with `use`.

```ruby
require "scenarist"
require "scenarist/adapters/rspec"
require "scenarist/http"
require "scenarist/http/rack"

Scenarist.configure(:orders, root: File.expand_path("scenarios", __dir__)) do |config|
  config.adapter = Scenarist::Adapters::RSpec.adapter
  config.use Scenarist::Standard
  config.use Scenarist::Http, transport: Scenarist::Http::Rack.new(App), base_path: "/api/"
  config.use Shipping        # an extension of the team
end
```

- `require "scenarist"` loads the core and `Scenarist::Standard`, with the Ruby standard library only. Each other extension and each adapter is one more `require`.
- `root` and `pattern` (default `**/*.yml`) say which files belong to the configuration. A suite can hold several configurations, one per directory, each with its own vocabulary and its own file suffix. A file belongs to the configuration with the longest root.
- `cache` keeps the loaded files on disk between runs, see [Load time](#load-time).
- A configuration is frozen once its block ends.
- `Scenarist.build { |config| ... }` builds a configuration without registering it, for a spec.

With the RSpec adapter, RSpec loads a scenario file like a spec file: `rspec spec/scenarios` runs every file under the directory, and `rspec spec/scenarios/orders.yml` runs one. Each example gets the tags of `config.tags` (default `[:scenario]`), so `config.include SomeHelpers, :scenario` gives the examples what the extensions need.

Without a test framework, `Scenarist::Runner.run(config.load(file))` runs a scenario and raises `Scenarist::Failure` on a failed check.

## The file format

This section describes what the core owns. The actions, options and matchers named in the examples come from extensions.

### File

| Key | Value |
|---|---|
| `description` | the name of the example |
| `tags` | tags of the example, e.g. `[slow]` |
| `setup` | named resources, built in order: `{ name: { type: action, attributes... } }` |
| `steps` | ordered steps: `{ action: argument, ...options }` |
| `tests` | instead of `description` and `steps`: several examples in one file |
| `kind` | the schema of the file, when it is not the default one (see [Kinds](#a-kind)) |
| `canary` | `{ guards:, fails_with: }`: the scenario is built to fail (see [Canaries](#canaries)) |

An extension adds its own keys. An unknown key is refused when the file is loaded.

### Setup

A resource in `setup` is a hash of attributes with a `type`: the action that builds it. The type defaults to the name of the resource. `order:` alone is enough without attributes, and `first: order` gives the type alone. A resource is bound under its name.

### Steps

A step is a hash with exactly one action. The other keys are options of the step. A step without an argument is a string (`- notifications`), or a key without a value when it has options (`- notifications:` then `expect:`).

A step runs in this order: the references of its argument and its options are resolved, the action runs, the result is bound, then the options that check the result run.

### References

A step binds its result under the name of its action (`- get: ...` binds `$get`), or under `as` when it has one. A later step with the same name replaces it.

A value that starts with `$` is a reference. `$order` is the bound value, and `$order.lines.0.code` reads a path in it, list items by index. A reference inside a text is replaced by its value (`orders/$order.code`). A reference must name a resource or a step bound before it: a file with an unknown name is refused when it is loaded.

### Tests

A file with several examples that share their setup has `tests`: a list of tests, each with its own `description` and `steps`, and optionally `setup`, `tags` and the keys of extensions. Each test runs as its own example, after the `setup` of the file and then its own. A test cannot bind a name of the file `setup` again, and its `tags` are added to the ones of the file.

```yaml
tenant: { name: globex }
setup:
  shared: order
tests:
  - description: reads the order
    steps:
      - get: orders/shared
        expect: { code: shared }
  - description: runs as another tenant
    tenant: { name: initech }
    steps:
      - get: orders
        expect: [{ code: shared }]
```

### Repeat

`repeat: 3` with `step:` runs that step 3 times, as steps `N.0` to `N.2`. In the step, `$index` is replaced by 0, 1 then 2: alone as a value it is the number, inside a text its digits. An `as` in the step needs `$index`, so that each run is bound under its own name. An `as` next to `repeat` binds the results of the runs as a list.

```yaml
- repeat: 3
  as: orders
  step:
    create_order: { code: order_$index, quantity: 1 }
- get_order: { code: $orders.2.code }
```

The step can be any step, except another `repeat`.

### Expected values

An expected value is compared with an actual value like this:

- a hash: the actual hash holds these keys with matching values, and other keys are ignored;
- a list: the actual list has exactly these items, in this order;
- a hash with one key that starts with `~`: a matcher (see below);
- any other value: equality, `null` included.

A failure shows the expected value next to the part of the actual value that it names, so a partial hash is compared with the same keys of the actual hash. A key that the actual hash does not have is shown as `<missing>`.

Matchers start with `~`, so an expected key named `format` is a plain key. A hash with a `~` key must be one registered matcher alone.

## The standard vocabulary

`Scenarist::Standard` is an extension like the others, loaded with the core. A team that wants other words leaves it out.

### Options

| Option | Value |
|---|---|
| `as` | the name the result is bound under |
| `expect` | the expected result of the step, compared once the step has run. The step still binds its result |
| `because` | next to `expect`: how the expected values come out. A failed `expect` prints it above the expected and actual values |
| `error` | the step must answer this error. The value is an expected value, compared with the error in the shape its action gives it. The step binds nothing |

`error` cannot go with `expect` or `as`. An action lists the options it takes: `expect` and `error` are offered to the actions that name them.

The shape of an error belongs to the action that answers it. An HTTP step answers `{ status:, body: }` and a `graphql` step the list of errors, unless the configuration gives them the error shape of the application. An application with one error shape can also check every expected error when a file is loaded:

```ruby
config.use Scenarist::Standard, expected_error: lambda { |error, at|
  at.call("`error` takes status and code") unless error.is_a?(Hash) && (error.keys - %w[status code]).empty?
  error                                    # the value to compare, which can differ from the one written
}
```

### Steps

- `value: { value: ... }` binds a value with its references resolved. `value: { text: "orders/$order.code" }` binds a text with its references replaced. It is mostly used in `setup`.
- `expect: { $reference: expected }` compares each reference with its expected value. It binds nothing, and it is for values bound earlier, such as a `setup` resource.

### Matchers

- `{ ~unordered: [...] }`: the actual list has exactly these items, in any order;
- `{ ~exact: {...} }`: the actual hash has exactly these keys, and so has every hash nested in it, in lists, `~unordered` and `~json` included. Matchers apply inside it at any depth;
- `{ ~length: n }`: a list of `n` items;
- `{ ~length: n, ~match: expected }`: a list of `n` items, which as a whole matches `expected`;
- `{ ~not: value }`: any value but this one;
- `{ ~format: uuid | date | iso8601 }`: a string of that format. A configuration adds its own with `config.format`;
- `{ ~time: value }`: a time in the same second;
- `{ ~decimal: value }`: a number or a numeric string of the same value (`"1550.0"` for `1550`);
- `{ ~json: expected }`: a string that holds JSON whose parsed value matches.

## The extensions shipped with the library

Each one is optional and lives in its own file. Without one of them, the core and the others still load, and a file that uses its words is refused when it is loaded, with a message that names the missing action or key.

### HTTP (`scenarist/http`)

```ruby
config.use Scenarist::Http,
  transport: Scenarist::Http::Rack.new(App),
  authenticate: ->(request, context, step) { request.headers["X-Token"] = context.bindings.fetch("tenant").token },
  base_path: "/api/"
```

It adds the steps `get`, `post`, `put`, `patch` and `delete`, with the path as argument. A relative path is called under `base_path` (a text, or a lambda of `(context, step)`), and a path that starts with `/` is called as written. References in a path are escaped.

| Option | Value |
|---|---|
| `body` | the body (not on `get`): sent as JSON, or as written when it is a text |
| `form` | a body sent URL-encoded, instead of `body` |
| `params` | the query string, added after the one written in the path |
| `headers` | request headers, over the default ones and over what `authenticate` set |
| `status` | the expected status of the response: a code or a matcher. A step with `status` accepts an error response of that status, and binds its body as it is |
| `raw` | `true` binds the whole response body, when the configuration unwraps it |

| Setting | Role |
|---|---|
| `transport` | an object with `call(context, request)` that gives a `Scenarist::Http::Response`. Shipped: `Http::Rack` (a Rack application, no dependency), `Http::RailsSession` (the integration session of the running example), `Http::NetHttp` (a running server) |
| `authenticate` | changes the request before it is sent |
| `unwrap` | gives the result of the step from the parsed body. By default it is the body |
| `failure` | says whether a response is an error. By default a status of 400 or more. A step without `error` and without `status` fails on such a response |
| `error` | gives the error of a response, compared with the `error` option. By default `{ status:, body: }` |
| `headers` | the default headers |

An application whose responses share one envelope gives its own `unwrap` and `error`:

```ruby
# { "order": { ... } } is read as the order, and { "orders": [...], "meta": { ... } } as the list.
unwrap: Scenarist::Http::Envelope.new(single_key: true, ignore: %w[meta]),
error: ->(response, body) { {"status" => response.status, "code" => body["code"]} }
```

The request goes through the hooks of `:request` (see [Hooks](#a-hook)).

### GraphQL (`scenarist/graphql`)

```ruby
config.use Scenarist::GraphQL, executor: Scenarist::GraphQL::InProcess.new(AppSchema)
```

It adds the step `graphql`, with the query as argument, and the options `variables` and `raw`. The step binds the value of the single field of `data`, or `data` when it has several fields. An answer with errors fails the step, unless the step has an `error`, which is compared with the list of errors. `error: ->(errors) { ... }` gives another shape.

The executor is an object with `call(context, step, query:, variables:)`. Shipped: `GraphQL::InProcess` (a schema with `execute`, and a lambda that builds the GraphQL context of a step) and `GraphQL::HttpEndpoint` (a `POST` through an HTTP transport).

### Jobs (`scenarist/jobs`)

```ruby
config.use Scenarist::Jobs, drain: Scenarist::Jobs::ActiveJob.new
```

`drain` runs after the action of every step, before its result is compared. `Jobs::ActiveJob` runs the jobs of the ActiveJob test adapter until none is left. Any object with `call(context)` works.

### Time travel (`scenarist/time_travel`)

```ruby
config.use Scenarist::TimeTravel, clock: Scenarist::TimeTravel::ActiveSupportClock.new
```

- `travel: <time>` moves the clock.
- `at: <time>` next to a step moves the clock before the step runs. `at` at the top of the file or on a test moves it before the setup.
- `@now`, `@now+10d` and `@now-1h` (units s, m, h, d) are times in ISO 8601, resolved when the step runs.

The clock is an object with `travel(context, time)`, `now(context)` and `reset(context)`. `ActiveSupportClock` uses the time helpers of ActiveSupport.

### Recorded calls (`scenarist/recorded_calls`)

```ruby
config.use Scenarist::RecordedCalls,
  name: "notifications",
  start: ->(context, recorder) { App.notifier = ->(payload) { recorder.record(context, payload) } }
```

It adds one step, named by `name`, that binds what the application sent out since the previous step of that name, in order. The calls of the setup are left out.

`start` runs before each scenario and wires the recording. `RecordedCalls::WebMock.capture(context, recorder, url)` records the JSON body of every request to a URL.

Without a `filter` the step takes no argument. A filter is an object with `validate(name, args, at)` and `call(calls, args)`: it gives the step an argument that keeps some of the calls. `RecordedCalls::Patterns` (`scenarist/recorded_calls/patterns`) is one:

```ruby
filter: Scenarist::RecordedCalls::Patterns.new(argument: "events", field: "event", known: -> { %w[order.shipped] })
```

```yaml
- notifications: { events: [order.*] }      # the calls whose `event` matches a pattern
```

A pattern that matches none of the `known` values is refused when the file is loaded.

### Builders (`scenarist/builders`)

```ruby
config.use Scenarist::Builders,
  steps: {"order" => {
    defaults: ->(name) { {"code" => name, "quantity" => 1} },
    step: ->(attributes) { {"post" => "/orders", "body" => {"order" => attributes}} }
  }},
  factories: {"account" => {factory: :account, defaults: ->(name) { {"name" => name} }}},
  create: Scenarist::Builders::FACTORY_BOT
```

A builder is an action that takes a hash of attributes, merged over the defaults computed from the name of the resource. A step builder becomes, when the file is loaded, the step that `step` gives: a hash written as in a file, whose first key is the action. A factory builder calls `create.(context, factory, attributes)`.

### Catalog (`scenarist/catalog`)

```ruby
require "scenarist/catalog"
require "scenarist/catalog/http_entry"

config.use Scenarist::Catalog,
  file: File.expand_path("actions.yml", __dir__),
  types: [Scenarist::Catalog::HttpEntry.new]
```

A catalog names steps in a YAML file. A step with one of these names becomes the step it stands for when the file is loaded. The catalog knows no kind of step: each entry type of `types` recognizes its entries by a key, validates them and expands a step.

```yaml
# actions.yml
- { name: create_order, method: post, path: orders, root: order }
- { name: delete_order, method: delete, path: "orders/:code", default_params: { code: $order.code } }

# a scenario
- create_order: { code: first, quantity: 1 }
- delete_order:
```

`default_params` gives arguments the step can leave out, each a reference. The step gets one only when the resource of the reference is bound before it.

`Catalog::HttpEntry` reads the entries with `method`:

- `:name` in the path takes the argument `name`.
- The other arguments make the body, under the `root` of the entry, or the query string of a `get` or `delete`.
- The step gives the value under `response_root`, or under `root`. `raw_response: true` gives the whole response.
- `keys:` adds keys to the entries, each with its validation, and `path:` rewrites the path of an entry.

`Catalog::GraphQLEntry` (`scenarist/catalog/graphql_entry`) reads the entries with `graphql`: a query, whose variables are the arguments, or one variable named by `variable`.

An entry type of the application is an object with `name`, `key`, `label`, `keys`, `filled`, `validate(definition, at)`, `target(definition)` and `expand(name, definition, args, step)`.

A name has one entry. A `pick` lets a name have several, for example one per API version: `pick.call(name, entries, step, load)` gives the entry of a step or raises an `ArgumentError` that says why none fits, and `pick.validate(name, entries, invalid)` refuses a set of entries. `strip` lists the step options that only choose an entry.

### ActiveRecord values (`scenarist/active_record_values`)

A bound record is read as its attributes.

## Writing an extension

An extension is a plain Ruby object with `install(configuration)`. It registers what it adds through the methods below. `use` takes an instance, or a class with its settings.

Rules of the registries:

- A name registered twice fails at registration, with both extensions named: ``action `ping` is already registered by FirstTeam::Ping (second: SecondTeam::Ping)``.
- A key, an action or an option belongs to the extension that declared it. A file that uses a name no extension declared is refused when it is loaded.
- Hooks run in registration order.
- An extension never patches the core. It only registers.

Load-time callbacks receive `at`, a lambda that refuses the file with a message, the file and the line. Run-time callbacks receive the `context` of the running scenario:

| Method | Role |
|---|---|
| `context.bindings`, `context.bind(name, value)` | the bound values |
| `context.scenario.key("name")` | the value of a file key |
| `context.state(self)` | a hash of state for the extension, new for each scenario |
| `context.host` | the running example of the test framework |
| `context.resolve(value)` | a value with its references resolved |
| `context.match(label, actual, expected)` | compares, and reports a failed check |
| `context.fail(message)`, `context.abort(message)` | reports a failed check, or stops the step |
| `context.error(shape, message:)` | the result of an action that answered an error |

### An action

```ruby
class Shipping
  def install(config)
    config.action "ship_order",
      takes: %w[expect],
      validate: ->(step, at, _load) { at.call("`ship_order` takes the code of an order") unless step.args.is_a?(String) },
      call: ->(context, step) { App.ship(context.bindings.fetch("tenant"), step.args) }
  end
end
```

`call` gives the result of the step. `takes` lists the options the action accepts. `binds: false` binds nothing, and `binds: :explicit` only under `as`. `expand: ->(step, load) { step.with(action: "post", ...) }` rewrites the step into another one when the file is loaded: the catalog and the API builders work this way. `tags` name a family of actions, so that an option can attach itself to all of them.

### A step option

```ruby
config.option "token",
  on: [:http],                                   # every action with the tag :http
  validate: ->(_step, value, at, _load) { at.call("`token` takes a reference") unless value.to_s.start_with?("$") },
  before: ->(context, step, value) { context.state(self)[:token] = value }
config.conflict %w[token anonymous], "an anonymous request sends no token"
```

An option attaches itself with `on` (action names, tags, `:all` or a lambda of the action), or an action lists it in `takes`. `before` runs before the action and `after.(context, step, value, outcome)` after it. `apply.(step, value)` rewrites the step when the file is loaded. `conflict` refuses two keys of a step together, with the reason.

### A file key

```ruby
class Tenants
  def install(config)
    config.key "tenant",
      merge: :merge,                             # the value of a test is merged over the one of the file
      default: {},
      validate: ->(tenant, at) { at.call("`tenant` takes `name`") unless (tenant.keys - %w[name]).empty? },
      binds: ->(_tenant) { %w[tenant] },         # names bound before the first step
      metadata: ->(tenant) { {tenant: tenant.fetch("name", "acme")} }
    config.before_scenario do |context|
      context.bind("tenant", App.create_tenant(context.scenario.key("tenant").fetch("name", "acme")))
    end
  end

  def authenticate(request, context, _step)
    request.headers["X-Token"] = context.bindings.fetch("tenant").token
  end
end
```

The key is accepted at the top of the file, and on a test unless `scopes: [:file]`. The setup of the key is a `before_scenario` hook, and its teardown an `after_scenario` hook. `prelude` gives steps that run before the setup.

### A setup builder

```ruby
config.builder "order",
  defaults: ->(name) { {"code" => name, "quantity" => 1} },
  call: ->(context, step) { App.create_order(context.bindings.fetch("tenant"), step.args) }
```

`Scenarist::Builders` covers the usual cases: a builder that stands for another step, or a factory.

### A matcher and a format

```ruby
config.matcher "~between",
  validate: ->(expected, at, _matching) { at.call("`~between` takes two numbers") unless expected["~between"].is_a?(Array) },
  project: lambda { |actual, expected, _matching|
    low, high = expected["~between"]
    (actual.is_a?(Numeric) && actual.between?(low, high)) ? expected : actual
  }
config.format "order_code", /\A[a-z]+_\d+\z/     # for { ~format: order_code }
```

`project` gives `expected` when the actual value matches, and otherwise the value to show in the failure.

### A value resolver and a normalizer

```ruby
config.resolver "@",
  validate: ->(value, at) { at.call("invalid time `#{value}`") unless value.match?(/\A@now/) },
  resolve: ->(value, context) { clock.now(context).iso8601 }
config.normalize(App::Tenant) { |tenant| {"name" => tenant.name} }
```

A string value that starts with the prefix of a resolver is replaced when the step runs. `$` belongs to the core. A normalizer turns an object of the application into a hash before a reference reads a path in it and before it is compared.

### A hook

```ruby
config.before_scenario { |context| ... }
config.after_setup     { |context| ... }
config.before_step     { |context, step| ... }
config.after_action    { |context, step, outcome| App.run_jobs }     # before the result is compared
config.after_step      { |context, step, outcome| ... }
config.after_scenario  { |context| ... }                              # runs when a step raised too

# Around every HTTP request, the first registered outermost.
config.hook(:request) do |context, request, send_request|
  started = Time.now
  send_request.call.tap { |response| log(request, response, Time.now - started) }
end
```

An extension can run its own events with `context.run_hooks(:event, ...)` and `context.around(:event, ...) { ... }`.

### A kind

A file without `kind` is in the default schema. Another schema is registered with a `translate` that maps its content to the default schema.

```ruby
config.kind "smoke", translate: lambda { |data|
  data.except("kind", "paths").merge("steps" => data["paths"].map { |path| {"get" => path, "raw" => true} })
}
```

```yaml
kind: smoke
description: every page answers
paths: [orders, tenants]
```

`config.kind_required = true` refuses a file without `kind`.

### A file policy

```ruby
config.policy(stage: :source) { |_file, invalid, source| invalid.call("the file must start with a comment") unless source.start_with?("#") }
config.policy { |data, invalid| invalid.call("`description` is too long") if data["description"].to_s.size > 80 }
```

A `:source` policy gets the path of the file, `invalid` and the text of the file, which is read once. A `:data` policy gets the parsed content.

### A test framework adapter

`config.adapter` is an object with `failure_class`, `aggregate(host, label) { ... }`, `fail(host, message, expected:, actual:)`, `abort(message)` and `relative_path(file)`. `Adapters::Plain` (the default) raises `Scenarist::Failure`. `Adapters::RSpec` is the only file of the library that names RSpec.

## Canaries

A canary is a scenario built to fail. It asserts something false, so that its failure proves one assertion mechanism still asserts.

```yaml
description: fails when a value is not the expected one
canary: { guards: equality, fails_with: "Actual:   1" }
```

A canary passes when the scenario fails with the text of `fails_with`. It fails in two cases: the scenario passes ("Canary passed: equality no longer asserts anything"), or it fails for another reason. A new way to assert gets one canary, as small as possible. `spec/sample/scenarios/canaries` holds the ones of the sample setup.

## Load errors

A file is validated before any step runs. An unknown key, action, option, matcher, format or reference is refused, with the file and the line of the step:

```
spec/scenarios/orders.yml:7: step 2 (get): `get` does not take ["variables"]
```

## Load time

The scenario files are parsed, checked and turned into examples when the suite loads, so their cost grows with the number of files. The loader keeps it low:

- a file is read, parsed and checked once, whatever its number of tests;
- the content and the line numbers come from one pass over the events of the YAML parser. The result is what `YAML.safe_load` gives with aliases allowed, and a tag that asks for another class is refused;
- tests with the same values for the keys, and no `setup` or prelude of their own, share their setup steps. An extension reads a loaded step and never changes it.

A configuration can also keep the loaded files on disk, so that a rerun skips the parse and the checks:

```ruby
Scenarist.configure(:orders, root: File.expand_path("scenarios", __dir__),
  cache: {dir: "tmp/cache/scenarios", depends_on: [File.expand_path("orders/*.rb", __dir__), -> { Order::STATES }]}) do |config|
```

An entry is found by the path and the content of the file, the code of the library, the Ruby version and `depends_on`. The library cannot know what the extensions of a configuration read at load time, so `depends_on` lists it:

| Item | What counts |
|---|---|
| a text | the content of the files the glob matches. A glob that matches no file is refused |
| a lambda | its result, computed once at the first load: a list of names an extension checks values against |
| another value | the value |

A change to any of them loads every file again. A dependency left out means a file that is not checked again after a change, so the list holds the files of every extension of the team and of its action catalogs. Only the files under `root` are kept, and a scenario whose steps hold an object with code is loaded at each run. An entry is never removed: the folder is deleted to drop them.

## Development

```
bundle exec rspec        # from this directory
```

The specs run without the application that hosts the library. `spec/isolation_spec.rb` fails when the core reads a constant it does not define, when a file names its host application, and when an extension cannot be left out.
