# frozen_string_literal: true

require "scenarist/active_record_values"

RSpec.describe Scenarist::Builders do
  let(:created) { [] }
  let(:config) do
    records = created
    Scenarist.build do |each_config|
      each_config.use Scenarist::Standard
      each_config.use Scenarist::Http, transport: ->(*) {}
      each_config.use described_class,
        steps: {"order" => {defaults: ->(name) { {"code" => name, "quantity" => 1} }, takes: %w[error],
                            step: ->(attributes) { {"post" => "/orders", "body" => {"order" => attributes}, "response_root" => "order"} }},
                "note" => {step: ->(attributes) { {"put" => "/notes", "body" => attributes} }}},
        factories: {"account" => {factory: :team_account, defaults: ->(name) { {"name" => name} }}, "user" => {}},
        create: lambda { |_context, factory, attributes|
          records << [factory, attributes]
          attributes
        }
    end
  end

  it "expands a step builder into the step it stands for, with its attributes over its defaults" do
    scenario = load_scenario(config, "description: x\nsetup:\n  first: { type: order, quantity: 2 }\n  memo: { type: note, text: hi }\n")

    expect(scenario.steps.map { |step| [step.action, step.args, step.options, step.name] }).to eq([
      ["post", "/orders", {"body" => {"order" => {"code" => "first", "quantity" => 2}}, "response_root" => "order"}, "first"],
      ["put", "/notes", {"body" => {"text" => "hi"}}, "memo"]
    ])
  end

  it "creates the resource of a factory builder, and binds it" do
    runner = Scenarist::Runner.new(load_scenario(config, "description: x\nsetup:\n  acme: { type: account, plan: pro }\n  user:\n"))
    runner.run

    expect(created).to eq([[:team_account, {"name" => "acme", "plan" => "pro"}], [:user, {}]])
    expect(runner.context.bindings).to eq("acme" => {"name" => "acme", "plan" => "pro"}, "user" => {})
  end

  it "takes the options its builder lists" do
    expect { load_scenario(config, "description: x\nsetup:\n  first: { type: order, error: { status: 422 } }\n") }.not_to raise_error
    expect { load_scenario(config, "description: x\nsetup:\n  memo: { type: note, error: { status: 422 } }\n") }
      .to raise_error(Scenarist::InvalidScenario, /`note` does not take \["error"\]/)
  end

  it "needs what creates a resource when it has factories, and ships the FactoryBot one" do
    factory_bot = Class.new { def self.create(factory, **attributes) = [factory, attributes] }
    stub_const("FactoryBot", factory_bot)

    expect(described_class::FACTORY_BOT.call(nil, :user, {"name" => "ana"})).to eq([:user, {name: "ana"}])
    expect { described_class.new(factories: {"user" => {}}) }.to raise_error(Scenarist::ConfigurationError, /`factories` need `create`/)
  end

  describe Scenarist::ActiveRecordValues do
    it "reads a record as its attributes" do
      stub_const("ActiveRecord::Base", Class.new { def attributes = {"id" => 7, "name" => "acme"} })
      config = Scenarist.build do |each_config|
        each_config.use Scenarist::Standard
        each_config.use described_class
        each_config.action "account", call: ->(*) { ActiveRecord::Base.new }
      end

      expect { run_scenario(config, "description: x\nsteps:\n  - account\n  - expect: { $account.id: 7, $account: { name: acme } }\n") }
        .not_to raise_error
    end
  end
end
