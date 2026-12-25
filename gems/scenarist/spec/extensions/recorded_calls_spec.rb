# frozen_string_literal: true

require "scenarist/recorded_calls/webmock"

RSpec.describe Scenarist::RecordedCalls do
  # The nested group describes the WebMock adapter, so `described_class` is not the recorder there.
  let(:recorder) do
    Scenarist::RecordedCalls.new(name: "emails", type_key: "kind", types: -> { %w[order.created order.paid] }) # rubocop:disable RSpec/DescribedClass
  end
  let(:config) do
    each_recorder = recorder
    Scenarist.build do |each_config|
      each_config.use Scenarist::Standard
      each_config.use each_recorder
      each_config.action "send_email", binds: false, call: ->(context, step) { each_recorder.record(context, {"kind" => step.args}) }
    end
  end

  it "gives the calls recorded since the previous step of its name, of the types asked, without the ones of the setup" do
    run_scenario(config, <<~YAML)
      description: x
      setup:
        welcome: { type: send_email }
      steps:
        - send_email: order.created
        - send_email: order.paid
        - emails: { types: [order.c*] }
          expect: [{ kind: order.created }]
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

  it "refuses another argument than `types`, and a pattern that matches no known type" do
    expect { load_scenario(config, "description: x\nsteps:\n  - emails: { since: 1 }\n") }
      .to raise_error(Scenarist::InvalidScenario, /`emails` takes `types`/)
    expect { load_scenario(config, "description: x\nsteps:\n  - emails: { types: order.* }\n") }
      .to raise_error(Scenarist::InvalidScenario, /`types` takes a list of patterns/)
    expect { load_scenario(config, "description: x\nsteps:\n  - emails: { types: [invoice.*] }\n") }
      .to raise_error(Scenarist::InvalidScenario, /`invoice.\*` matches no emails type/)
  end

  it "starts its recording before each scenario, and runs its own load-time check" do
    started = []
    each_recorder = described_class.new(name: "emails", type_key: "kind",
      start: ->(context, recorder) { started << [context.class, recorder.name] },
      validate: ->(_step, at, _load) { at.call("`emails` needs a mailbox") })
    config = Scenarist.build { |each_config| each_config.use each_recorder }

    expect { load_scenario(config, "description: x\nsteps:\n  - emails\n") }.to raise_error(Scenarist::InvalidScenario, /`emails` needs a mailbox/)
    run_scenario(config, "description: x\n")
    expect(started).to eq([[Scenarist::Context, "emails"]])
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
