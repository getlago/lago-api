# frozen_string_literal: true

RSpec.describe Scenarist::Loader do
  subject(:scenario) { config.load(path) }

  let(:config) { Sample.build }
  let(:path) { scenario_file(yaml) }

  def steps
    scenario.steps.map { |step| [step.action, step.name, step.line, step.label] }
  end

  context "with a setup and steps" do
    let(:yaml) do
      <<~YAML
        description: reads an order
        tags: [orders]
        setup:
          first:
          second: order
          third: { type: order, quantity: 3 }
          note: { type: value, value: [1, 2] }
        steps:
          - get: orders/$first.code
            as: read
          - ship_order: first
          - notifications
          - expect:
              $read: { code: first }
      YAML
    end

    it "gives the setup resources, then the steps, each with its binding, its line and its label" do
      expect { scenario }.to raise_error(Scenarist::InvalidScenario, /:4: setup first \(first\): unknown action `first`/)
    end

    context "when each resource names an action" do
      let(:yaml) { super().sub("first:\n", "first: order\n") }

      it "gives the setup resources, then the steps, each with its binding, its line and its label" do
        expect(scenario).to have_attributes(description: "reads an order", tags: [:orders], setup_size: 4, canary: nil)
        expect(steps).to eq([
          ["post", "first", 4, "setup first (order)"],
          ["post", "second", 5, "setup second (order)"],
          ["post", "third", 6, "setup third (order)"],
          ["value", "note", 7, "setup note (value)"],
          ["get", "read", 9, "step 1 (get)"],
          ["ship_order", "ship_order", 11, "step 2 (ship_order)"],
          ["notifications", "notifications", 12, "step 3 (notifications)"],
          ["expect", nil, 13, "step 4 (expect)"]
        ])
        # A builder merges its attributes over its defaults, computed from the name of the resource.
        expect(scenario.steps[2].options["body"]).to eq("order" => {"code" => "third", "quantity" => 3})
        expect(scenario.steps[4].options).to eq({})
      end
    end
  end

  context "with a repeated step" do
    let(:yaml) do
      <<~YAML
        description: repeats a step
        steps:
          - repeat: 2
            step:
              create_order: { code: o_$index, quantity: 1, note: Order $index }
              as: order_$index
              expect: { code: o_$index, quantity: $index }
          - repeat: 2
            as: orders
            step: { get_order: { code: o_$index } }
          - get_order: { code: $orders.1.code }
      YAML
    end

    it "expands it once per index from 0, with `$index` replaced, and collects the runs under its `as`" do
      expect(scenario.steps.map { |step| [step.args, step.name, step.label, step.collect] }).to eq([
        ["orders", "order_0", "step 1.0 (create_order)", nil],
        ["orders", "order_1", "step 1.1 (create_order)", nil],
        ["orders/o_0", "get_order", "step 2.0 (get_order)", ["orders", 0]],
        ["orders/o_1", "get_order", "step 2.1 (get_order)", ["orders", 1]],
        ["orders/$orders.1.code", "get_order", "step 3 (get_order)", nil]
      ])
      expect(scenario.steps[1].options).to include(
        "body" => {"order" => {"code" => "o_1", "quantity" => 1, "note" => "Order 1"}},
        "expect" => {"code" => "o_1", "quantity" => 1}
      )
    end
  end

  context "with tests" do
    subject(:scenarios) { config.load_all(path) }

    let(:yaml) do
      <<~YAML
        tags: [orders]
        tenant: { name: globex }
        at: "2030-01-01T00:00:00Z"
        setup:
          shared: order
        tests:
          - description: keeps the keys of the file
            tags: [slow]
            steps: [get_orders]
          - description: has its own keys and setup
            tenant: { name: initech }
            at: "2031-01-01T00:00:00Z"
            setup:
              own: order
            steps: [get_orders]
      YAML
    end

    it "gives one scenario per test, with the setup of the file then its own, and the keys of the file under its own" do
      expect(scenarios.map { |each_scenario| each_scenario.to_h.values_at(:description, :tags, :setup_size, :metadata) }).to eq([
        ["keeps the keys of the file", %i[orders slow], 2, {tenant: "globex"}],
        ["has its own keys and setup", %i[orders], 3, {tenant: "initech"}]
      ])
      expect(scenarios.map { |each_scenario| each_scenario.steps.map(&:label) }).to eq([
        ["at", "setup shared (order)", "test 1 step 1 (get_orders)"],
        ["at", "setup shared (order)", "setup own (order)", "test 2 step 1 (get_orders)"]
      ])
      # The key of a file can run steps before the setup: `at` moves the clock.
      expect(scenarios.map { |each_scenario| each_scenario.steps.first.to_h.values_at(:action, :args, :line) }).to eq([
        ["travel", "2030-01-01T00:00:00Z", 3], ["travel", "2031-01-01T00:00:00Z", 12]
      ])
      expect(scenarios.map { |each_scenario| each_scenario.key("tenant") }).to eq([{"name" => "globex"}, {"name" => "initech"}])
    end

    it "reads and parses the file once for all its tests" do
      allow(File).to receive(:read).and_call_original
      allow(Scenarist::Lines).to receive(:load).and_call_original

      expect(scenarios.size).to eq(2)
      expect(File).to have_received(:read).with(path).once
      expect(Scenarist::Lines).to have_received(:load).once
    end
  end

  context "with tests that have the same keys" do
    subject(:scenarios) { config.load_all(path) }

    let(:yaml) do
      <<~YAML
        setup:
          shared: order
        tests:
          - description: first
            steps: [{ get: orders/$shared.code, as: read }]
          - description: second
            steps: [{ get: orders/$shared.code }]
          - description: another tenant
            tenant: { name: initech }
            steps: [{ get: orders/$shared.code }]
          - description: its own setup
            setup:
              own: order
            steps: [{ get: orders/$own.code }]
      YAML
    end

    it "shares the setup steps between them, and not with a test that has other keys or its own setup" do
      setups = scenarios.map { |each_scenario| each_scenario.steps.first(each_scenario.setup_size) }

      expect(setups.map { |steps| steps.map(&:label) }).to eq([["setup shared (order)"]] * 3 + [["setup shared (order)", "setup own (order)"]])
      expect(setups[1].first).to be(setups[0].first)
      expect(setups[2].first).not_to be(setups[0].first)
      expect(setups[3].first).not_to be(setups[0].first)
      expect(scenarios).to eq(scenarios.each_index.map { |test| config.load(path, test:) })
    end

    it "keeps the names of a test out of the next one" do
      path = scenario_file(yaml.sub("steps: [{ get: orders/$shared.code }]", "steps: [{ expect: { $read: {} } }]"))

      expect { config.load_all(path) }.to raise_error(Scenarist::InvalidScenario, /test 2 step 1 \(expect\): `\$read`: no resource or step is bound as `read` before/)
    end
  end

  context "with a named action that has default params" do
    let(:yaml) { "description: deletes\nsetup:\n  order:\nsteps:\n  - delete_order\n  - delete_order: { code: other }\n" }

    it "adds the default params the step leaves out when their resource is bound before it" do
      expect(scenario.steps.drop(1).map(&:args)).to eq(["orders/$order.code", "orders/other"])
    end

    it "leaves a default param out when its resource is not bound before the step" do
      path = scenario_file("description: deletes\nsteps:\n  - delete_order\n  - { value: { value: 1 }, as: order }\n")

      expect { config.load(path) }.to raise_error(Scenarist::InvalidScenario, /step 1 \(delete_order\): `delete_order` needs `code` for its path/)
    end
  end

  describe "kinds" do
    it "maps the content of a named kind to the default schema" do
      scenario = config.load(scenario_file("kind: smoke\ndescription: answers\npaths: [orders, tenants]\n"))

      expect(scenario.steps.map { |step| [step.action, step.args, step.options] }).to eq([
        ["get", "orders", {"raw" => true}], ["get", "tenants", {"raw" => true}]
      ])
    end

    it "takes a file without `kind` as the default schema, unless the configuration requires a kind" do
      strict = Scenarist.build do |each_config|
        each_config.kind "flow"
        each_config.kind_required = true
      end

      expect(config.load(scenario_file("description: x\n")).steps).to be_empty
      expect(strict.load(scenario_file("kind: flow\ndescription: x\n")).steps).to be_empty
      expect { strict.load(scenario_file("description: x\n")) }.to raise_error(Scenarist::InvalidScenario, /`kind` must be one of flow/)
      expect { Scenarist.build {}.load(scenario_file("kind: flow\ndescription: x\n")) }
        .to raise_error(Scenarist::InvalidScenario, /`kind` names no registered kind: leave it out/)
    end
  end

  describe "policies" do
    let(:config) do
      Scenarist.build do |each_config|
        each_config.policy(stage: :source) { |_file, invalid, source| invalid.call("the file must start with a comment") unless source.start_with?("#") }
        each_config.policy { |data, invalid| invalid.call("a description ends without a period") if data["description"].end_with?(".") }
      end
    end

    it "refuses a file on its source, then on its content" do
      expect { config.load(scenario_file("description: x\n")) }.to raise_error(Scenarist::InvalidScenario, /:1: the file must start with a comment/)
      expect { config.load(scenario_file("# Why.\ndescription: x.\n")) }.to raise_error(Scenarist::InvalidScenario, /a description ends without a period/)
      expect(config.load(scenario_file("# Why.\ndescription: x\n")).description).to eq("x")
    end
  end

  {
    "a file that holds no hash" => ["- a\n", /:1: the file must hold a hash/],
    "an unknown top-level key" => ["description: x\nother: 1\n", %r{:1: unknown keys \["other"\]}],
    "an unknown kind" => ["kind: other\ndescription: x\n", /`kind` must be one of smoke/],
    "no description" => ["steps: []\n", /`description` is required/],
    "tags that are not names" => ["description: x\ntags: [1]\n", /`tags` takes a list of names/],
    "a setup that is not a hash" => ["description: x\nsetup: [order]\n", /`setup` takes a hash of named resources/],
    "steps that are not a list" => ["description: x\nsteps: { get: orders }\n", /`steps` takes a list/],
    "a key its extension refuses" => ["description: x\ntenant: { colour: red }\n", /:1: `tenant` takes `name`/],
    "a canary without its keys" => ["description: x\ncanary: { guards: x }\n", /`canary` takes `guards` \(the mechanism\) and `fails_with`/],
    "a setup name YAML reads as a boolean" => ["description: x\nsetup:\n  on: order\n", /:1: `true` is not a valid name: quote it or pick another/],
    "an unknown action in the setup" => ["description: x\nsetup:\n  a: { type: fly }\n", /:3: setup a \(fly\): unknown action `fly`/],
    "a builder that takes no hash" => ["description: x\nsetup:\n  a: { type: order }\nsteps:\n  - order: [1]\n", /step 1 \(order\): `order` takes a hash of attributes/],
    "a step that is not a hash" => ["description: x\nsteps:\n  - [get, orders]\n", /:3: step 1 must be a hash or an action name/],
    "an unknown action" => ["description: x\nsteps:\n  - fly: away\n", /:3: step 1 must have exactly one action: \["fly"\]/],
    "two actions" => ["description: x\nsteps:\n  - { get: orders, post: orders }\n", /step 1 must have exactly one action/],
    "an unknown option" => ["description: x\nsteps:\n  - get: orders\n    variables: {}\n", /:3: step 1 \(get\): `get` does not take \["variables"\]/],
    "a reference bound later" => [
      "description: x\nsteps:\n  - get: orders/$order.code\n  - get: orders\n    as: order\n",
      /:3: step 1 \(get\): `\$order.code`: no resource or step is bound as `order` before/
    ],
    "an invalid time" => ["description: x\nsteps:\n  - travel: \"@later\"\n", /invalid time `@later`/],
    "an unknown format" => [
      "description: x\nsetup:\n  id: { type: value, value: x }\nsteps:\n  - expect:\n      $id: { ~format: other }\n", /unknown format `other`/
    ],
    "an expect step whose key is no reference" => ["description: x\nsteps:\n  - expect: { id: 1 }\n", /`id` is not a reference/],
    "a value step without value or text" => ["description: x\nsteps:\n  - value: { other: 1 }\n", /`value` takes `value:` or `text:`/],
    "an inline expect on a step that takes none" => ["description: x\nsteps:\n  - travel: \"@now+1d\"\n    expect: x\n", /`travel` does not take \["expect"\]/],
    "an inline expect that refers to its own step" => [
      "description: x\nsteps:\n  - get: orders\n    as: list\n    expect: $list\n", /`\$list`: no resource or step is bound as `list` before/
    ],
    "an unknown matcher in an inline expect" => ["description: x\nsteps:\n  - notifications:\n    expect: [{ ~exat: x }]\n", /`~exat` must be one of/],
    "a pattern that matches no type of a recorder" => [
      "description: x\nsteps:\n  - notifications: { events: [unknown.*] }\n", /`unknown.\*` matches no notifications event/
    ],
    "a named action without the argument of its path" => [
      "description: x\nsteps:\n  - get_order: { quantity: 1 }\n", /step 1 \(get_order\): `get_order` needs `code` for its path/
    ],
    "a named action with an option its arguments fill" => [
      "description: x\nsteps:\n  - create_order: { code: x }\n    body: { order: {} }\n", /`create_order` does not take \["body"\]/
    ],
    "error with expect" => [
      "description: x\nsteps:\n  - get: orders\n    error: { status: 404 }\n    expect: {}\n", /step 1 \(get\): `error` and `expect` cannot go together/
    ],
    "error with as" => [
      "description: x\nsteps:\n  - get_order: { code: x }\n    error: { status: 404 }\n    as: f\n",
      /step 1 \(get_order\): `error` and `as` cannot go together: a step that answers an error binds nothing/
    ],
    "error with raw" => ["description: x\nsteps:\n  - get: orders\n    error: { status: 404 }\n    raw: true\n", /`error` and `raw` cannot go together/],
    "an error with an unknown matcher" => ["description: x\nsteps:\n  - get: orders\n    error: { ~exat: x }\n", /`~exat` must be one of/],
    "an error without a value" => ["description: x\nsteps:\n  - get: orders\n    error:\n", /`error` takes the expected error/],
    "a body on a get" => [
      "description: x\nsteps:\n  - get: orders\n    body: { code: x }\n", /`get` and `body` cannot go together: a GET sends no body: use `params`/
    ],
    "error with as in a repeated step" => [
      "description: x\nsteps:\n  - repeat: 2\n    step: { get: orders, error: { status: 404 }, as: f_$index }\n", /step 1.0 \(get\): `error` and `as` cannot go together/
    ],
    "a repeat without a step" => ["description: x\nsteps:\n  - repeat: 2\n", /step 1: `repeat` takes a number of times from 1, a `step`, and optionally `as`/],
    "a repeat of zero times" => ["description: x\nsteps:\n  - repeat: 0\n    step: { travel: \"@now+1d\" }\n", /step 1: `repeat` takes a number of times from 1/],
    "a repeat with another key" => ["description: x\nsteps:\n  - repeat: 2\n    step: { travel: \"@now+1d\" }\n    expect: {}\n", /step 1: `repeat` takes a number of times/],
    "a repeated step bound without $index" => [
      "description: x\nsteps:\n  - repeat: 2\n    step: { get_orders: {}, as: orders }\n", /step 1: `as` of a repeated step needs `\$index`/
    ],
    "a repeat bound under a name with $index" => [
      "description: x\nsteps:\n  - repeat: 2\n    as: f_$index\n    step: { get_orders: {} }\n", /step 1: `as` of a repeat takes a name, without `\$index`/
    ],
    "a nested repeat" => ["description: x\nsteps:\n  - repeat: 2\n    step: { repeat: 2, step: { travel: \"@now+1d\" } }\n", /step 1: a repeated step cannot repeat/],
    "tests with steps" => ["steps: []\ntests: [{ description: a, steps: [] }]\n", /`steps` goes in each test of `tests`/],
    "empty tests" => ["tests: []\n", /`tests` takes a list of tests, each with a `description`/],
    "a test without description" => ["tests: [{ steps: [] }]\n", /test 1: `description` is required/],
    "a test without steps" => ["tests: [{ description: a }]\n", /test 1: `steps` takes a list/],
    "a test with a key of the file only" => ["tests: [{ description: a, steps: [], canary: {} }]\n", /test 1: unknown keys \["canary"\]/],
    "two tests with one description" => [
      "tests: [{ description: a, steps: [] }, { description: a, steps: [] }]\n", /each test needs its own `description`: \["a"\]/
    ],
    "a test that rebinds a setup name" => [
      "setup: { a: order }\ntests: [{ description: a, setup: { a: order }, steps: [] }]\n", /test 1: the `setup` of the file already binds \["a"\]/
    ],
    "a test with a key its extension refuses" => ["tests: [{ description: a, tenant: { colour: red }, steps: [] }]\n", /test 1: `tenant` takes `name`/],
    "at on a travel" => ["description: x\nsteps:\n  - travel: \"@now+1d\"\n    at: \"@now\"\n", /step 1 \(travel\): `travel` takes no `at`/],
    "at that is not a time" => ["description: x\nsteps:\n  - get: orders\n    at: 3\n", /step 1 \(get\): `at` takes a time/],
    "at on a setup resource" => [
      "description: x\nsetup:\n  acme: { type: order, at: \"2026-03-01T00:00:00Z\" }\n", /`acme`: a `setup` resource takes no `at`: put `at` on the file or the test/
    ],
    "as on a setup resource" => ["description: x\nsetup:\n  acme: { type: order, as: other }\n", /`acme`: a `setup` resource is bound under its name, without `as`/],
    "because without expect" => ["description: x\nsteps:\n  - get: orders\n    because: 1 + 1\n", /step 1 \(get\): `because` explains an `expect`: add one/]
  }.each do |case_name, (yaml, message)|
    context "with #{case_name}" do
      let(:yaml) { yaml }

      it "raises before any step runs, with the line" do
        expect { scenario }.to raise_error(Scenarist::InvalidScenario, message)
      end
    end
  end
end
