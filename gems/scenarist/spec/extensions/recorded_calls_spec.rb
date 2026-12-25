# frozen_string_literal: true

require "scenarist/recorded_calls/patterns"
require "scenarist/recorded_calls/webmock"

RSpec.describe Scenarist::RecordedCalls do
  let(:filter) { nil }
  let(:recorder) do
    Scenarist::RecordedCalls.new(name: "emails", filter:) # rubocop:disable RSpec/DescribedClass
  end
  let(:config) do
    each_recorder = recorder
    Scenarist.build do |each_config|
      each_config.use Scenarist::Standard
      each_config.use each_recorder
      each_config.action "send_email", binds: false, call: ->(context, step) { each_recorder.record(context, {"kind" => step.args}) }
    end
  end

  it "gives the calls recorded since the previous step of its name, without the ones of the setup" do
    run_scenario(config, <<~YAML)
      description: x
      setup:
        welcome: { type: send_email }
      steps:
        - send_email: order.created
        - send_email: order.paid
        - emails:
          expect: [{ kind: order.created }, { kind: order.paid }]
        - emails:
          expect: []
        - send_email: order.paid
        - emails:
          as: last
        - expect: { $last: [{ kind: order.paid }] }
    YAML
  end

  it "says whether a scenario reads it, and names itself after its step" do
    context = Scenarist::Context.new(load_scenario(config, "description: x\nsteps:\n  - emails\n"), host: nil)
    other = Scenarist::Context.new(load_scenario(config, "description: x\nsteps:\n  - send_email: a\n"), host: nil)

    expect([recorder.used?(context), recorder.used?(other)]).to eq([true, false])
    expect(recorder.extension_name).to eq("Scenarist::RecordedCalls(emails)")
  end

  it "takes no argument without a filter" do
    expect { load_scenario(config, "description: x\nsteps:\n  - emails: { kinds: [order.*] }\n") }
      .to raise_error(Scenarist::InvalidScenario, /`emails` takes no argument/)
  end

  it "starts its recording before each scenario, and runs its own load-time check" do
    started = []
    each_recorder = described_class.new(name: "emails",
      start: ->(context, recorder) { started << [context.class, recorder.name] },
      validate: ->(_step, at, _load) { at.call("`emails` needs a mailbox") })
    config = Scenarist.build { |each_config| each_config.use each_recorder }

    expect { load_scenario(config, "description: x\nsteps:\n  - emails\n") }.to raise_error(Scenarist::InvalidScenario, /`emails` needs a mailbox/)
    run_scenario(config, "description: x\n")
    expect(started).to eq([[Scenarist::Context, "emails"]])
  end

  context "with a filter of its own" do
    let(:filter) do
      Class.new do
        def validate(name, args, at) = (at.call("`#{name}` takes a number of calls") unless args.is_a?(Integer))

        def call(calls, args) = calls.last(args)
      end.new
    end

    it "validates the argument of the step with it, and gives the calls it keeps" do
      run_scenario(config, "description: x\nsteps:\n  - send_email: a\n  - send_email: b\n  - emails: 1\n    expect: [{ kind: b }]\n")

      expect { load_scenario(config, "description: x\nsteps:\n  - emails: all\n") }
        .to raise_error(Scenarist::InvalidScenario, /`emails` takes a number of calls/)
    end
  end

  describe Scenarist::RecordedCalls::Patterns do
    let(:filter) { described_class.new(argument: "kinds", field: "kind", known: -> { %w[order.created order.paid] }) }

    it "gives the calls whose field matches one of the patterns of the step" do
      run_scenario(config, <<~YAML)
        description: x
        steps:
          - send_email: order.created
          - send_email: order.paid
          - emails: { kinds: [order.c*] }
            expect: [{ kind: order.created }]
          - send_email: order.paid
          - emails:
            expect: [{ kind: order.paid }]
      YAML
    end

    it "refuses another argument, and a pattern that matches no known value" do
      expect { load_scenario(config, "description: x\nsteps:\n  - emails: { since: 1 }\n") }
        .to raise_error(Scenarist::InvalidScenario, /`emails` takes `kinds`/)
      expect { load_scenario(config, "description: x\nsteps:\n  - emails: { kinds: order.* }\n") }
        .to raise_error(Scenarist::InvalidScenario, /`kinds` takes a list of patterns/)
      expect { load_scenario(config, "description: x\nsteps:\n  - emails: { kinds: [invoice.*] }\n") }
        .to raise_error(Scenarist::InvalidScenario, /`invoice.\*` matches no emails kind/)
    end
  end

  describe Scenarist::RecordedCalls::WebMock do
    it "records the JSON body of each request the stub receives" do
      stub = Class.new do
        attr_reader :block

        def to_return(&block) = @block = block
      end.new
      host = Class.new { define_method(:stub_request) { |_verb, _url| stub } }.new
      context = Scenarist::Context.new(load_scenario(config, "description: x\nsteps:\n  - emails\n"), host:)

      described_class.capture(context, recorder, "https://hooks.example.test")
      answer = stub.block.call(Struct.new(:body).new('{"kind":"order.paid"}'))

      expect(answer).to eq(status: 200, body: "")
      expect(context.state(recorder)[:calls]).to eq([{"kind" => "order.paid"}])
    end
  end
end
