# frozen_string_literal: true

RSpec.describe Scenarist::Runner do
  let(:events) { [] }
  let(:config) do
    recorded = events
    Scenarist.build do |each_config|
      each_config.use Scenarist::Standard
      each_config.action "echo", takes: %w[expect error], call: lambda { |_context, step|
        recorded << [:call, step.args]
        step.args
      }
      each_config.action "refuse", takes: %w[expect error], call: lambda { |context, step|
        context.error({"status" => step.args, "details" => {"a" => 1, "b" => 2}}, message: "refused with #{step.args}")
      }
      each_config.action "boom", call: ->(*) { raise ArgumentError, "boom" }
      each_config.option "late", on: ["echo"], resolve: :after, after: ->(_context, _step, value, _outcome) { recorded << [:late, value] }
      each_config.option "early", on: ["echo"], before: ->(_context, _step, value) { recorded << [:early, value] }
      each_config.normalize(Struct) { |struct| struct.to_h }
      %i[before_scenario after_setup after_scenario].each { |event| each_config.hook(event) { recorded << [event] } }
      %i[before_step after_action after_step].each { |event| each_config.hook(event) { |_context, step, *| recorded << [event, step.label] } }
    end
  end

  def run(yaml)
    run_scenario(config, yaml)
  end

  it "runs the hooks, the setup then the steps, and each option around its action" do
    run("description: x\nsetup:\n  a: { type: echo, value: 1 }\nsteps:\n  - echo: $a\n    early: $a.value\n    late: $a.value\n")

    expect(events).to eq([
      [:before_scenario],
      [:before_step, "setup a (echo)"], [:call, {"value" => 1}], [:after_action, "setup a (echo)"], [:after_step, "setup a (echo)"],
      [:after_setup],
      [:before_step, "step 1 (echo)"], [:early, "$a.value"], [:call, {"value" => 1}], [:after_action, "step 1 (echo)"],
      # A hook before the action receives the option as written, a hook after it the resolved value.
      [:late, 1],
      [:after_step, "step 1 (echo)"],
      [:after_scenario]
    ])
  end

  it "runs the after_scenario hooks when a step raises, and puts the line of the step on top of the backtrace" do
    path = scenario_file("description: x\nsteps:\n  - echo: 1\n  - boom\n")

    expect { described_class.run(config.load(path)) }.to raise_error(ArgumentError, "boom") { |error|
      expect(error.backtrace.first).to end_with("#{File.basename(path)}:4:in 'step 2 (boom)'")
    }
    expect(events.last).to eq([:after_scenario])
  end

  it "binds results under their name, in a list for a repeat, and reads paths in them" do
    runner = described_class.new(load_scenario(config, <<~YAML))
      description: x
      steps:
        - echo: { items: [{ code: a }] }
          as: first
        - repeat: 2
          as: runs
          step: { echo: "run $index" }
        - value: { text: "$first.items.0.code and $runs.1" }
          as: text
        - expect:
            $text: a and run 1
            $first.items: { ~length: 1 }
    YAML
    runner.run

    expect(runner.context.bindings).to include("first" => {"items" => [{"code" => "a"}]}, "runs" => ["run 0", "run 1"], "text" => "a and run 1")
  end

  it "reads a normalized value like a hash" do
    stub_const("Point", Struct.new(:x, :y))
    config.actions["echo"].call = ->(*) { Point.new(1, 2) }

    expect { run("description: x\nsteps:\n  - echo:\n    expect: { x: 1 }\n  - expect: { $echo.y: 2 }\n") }.not_to raise_error
  end

  it "fails on a path that the bound value does not have" do
    expect { run("description: x\nsteps:\n  - echo: { a: 1 }\n  - echo: $echo.b\n") }
      .to raise_error(Scenarist::InvalidScenario, '$echo.b: no `b` in {"a" => 1}')
  end

  describe "a failed check" do
    it "fails the step at its end, with every failed check and the reason given" do
      yaml = "description: x\nsteps:\n  - echo: { a: 1, b: 2 }\n  - expect: { $echo.a: 2, $echo.b: 3 }\n  - echo: never\n"

      expect { run(yaml) }.to raise_error(Scenarist::Failure, "$echo.a does not match.\nExpected: 2\nActual:   1\n\n$echo.b does not match.\nExpected: 3\nActual:   2")
      expect(events).not_to include([:call, "never"])

      expect { run("description: x\nsteps:\n  - echo: { a: 1 }\n    because: |\n      one,\n      not two.\n    expect: { a: 2 }\n") }
        .to raise_error(Scenarist::Failure, "The result of step 1 (echo) does not match.\nBecause:\n  one,\n  not two.\nExpected: {\"a\" => 2}\nActual:   {\"a\" => 1}")
    end
  end

  describe "an error" do
    it "fails a step that did not expect it, before the after_action hooks" do
      expect { run("description: x\nsteps:\n  - refuse: 404\n") }.to raise_error(Scenarist::Failure, "refused with 404")
      expect(events).not_to include([:after_action, "step 1 (refuse)"])
    end

    it "is compared with `error` like any expected value, in the shape its action gives, and binds nothing" do
      runner = described_class.new(load_scenario(config, "description: x\nsteps:\n  - refuse: 404\n    error: { status: 404, details: { a: 1 } }\n"))
      runner.run

      expect(runner.context.bindings).to be_empty
      expect { run("description: x\nsteps:\n  - refuse: 404\n    error: { status: 422 }\n") }
        .to raise_error(Scenarist::Failure, "the error does not match.\nExpected: {\"status\" => 422}\nActual:   {\"status\" => 404}")
      expect { run("description: x\nsteps:\n  - refuse: 404\n    error: { details: { ~exact: { a: 1 } } }\n") }
        .to raise_error(Scenarist::Failure, /Actual:   {"details" => {"a" => 1, "b" => 2}}/)
    end

    it "is compared with an error that is not a hash" do
      config.actions["refuse"].call = ->(context, step) { context.error(["refused", step.args], message: "refused") }

      expect { run("description: x\nsteps:\n  - refuse: 404\n    error: [refused, 404]\n") }.not_to raise_error
      expect { run("description: x\nsteps:\n  - echo: 1\n    error: [refused]\n") }
        .to raise_error(Scenarist::Failure, "the error does not match.\nExpected: [\"refused\"]\nActual:   nil")
    end

    it "goes through the `expected_error` of the application, which refuses it at load time or gives the value to compare" do
      config = Scenarist.build do |each_config|
        each_config.use Scenarist::Standard, expected_error: lambda { |error, at|
          at.call("`error` takes a status") unless error.is_a?(Integer)
          {"status" => error}
        }
        each_config.action "refuse", takes: %w[error], call: ->(context, step) { context.error({"status" => step.args, "reason" => "no"}, message: "refused") }
      end

      expect { run_scenario(config, "description: x\nsteps:\n  - refuse: 404\n    error: 404\n") }.not_to raise_error
      expect { run_scenario(config, "description: x\nsteps:\n  - refuse: 404\n    error: 422\n") }
        .to raise_error(Scenarist::Failure, /Expected: {"status" => 422}\nActual:   {"status" => 404}/)
      expect { load_scenario(config, "description: x\nsteps:\n  - refuse: 404\n    error: { status: 404 }\n") }
        .to raise_error(Scenarist::InvalidScenario, /`error` takes a status/)
    end

    it "fails a step that expected one and got a result" do
      expect { run("description: x\nsteps:\n  - echo: 1\n    error: { status: 404 }\n") }
        .to raise_error(Scenarist::Failure, /Actual:   {"status" => "<missing>"}/)
    end
  end

  describe "a canary" do
    def canary(expected, fails_with)
      "description: x\ncanary: { guards: equality, fails_with: \"#{fails_with}\" }\nsteps:\n  - echo: 1\n    expect: #{expected}\n"
    end

    it "passes when the scenario fails with the expected text" do
      expect { run(canary(2, "Actual:   1")) }.not_to raise_error
    end

    it "fails when the scenario passes, or fails for another reason" do
      expect { run(canary(1, "Actual:   1")) }.to raise_error(Scenarist::Failure, "Canary passed: equality no longer asserts anything")
      expect { run(canary(2, "Actual:   3")) }
        .to raise_error(Scenarist::Failure, /\ACanary failed for another reason than "Actual:   3":\nThe result of step 1/)
    end
  end

  describe "Context#around" do
    it "runs the block inside the hooks of an event, the first registered outermost" do
      config = Scenarist.build do |each_config|
        each_config.hook(:request) { |_context, value, inner| "a(#{inner.call})#{value}" }
        each_config.hook(:request) { |_context, _value, inner| "b(#{inner.call})" }
      end
      context = Scenarist::Context.new(Scenarist::Scenario.new(config:), host: nil)

      expect(context.around(:request, "!") { "sent" }).to eq("a(b(sent))!")
    end
  end
end
