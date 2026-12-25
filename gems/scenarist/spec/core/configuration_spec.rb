# frozen_string_literal: true

RSpec.describe Scenarist::Configuration do
  let(:first) { Class.new { def install(config) = config.action("ping", call: ->(*) {}) } }
  let(:second) { Class.new { def install(config) = config.action("ping", call: ->(*) {}) } }

  before do
    stub_const("FirstTeam::Ping", first)
    stub_const("SecondTeam::Ping", second)
  end

  it "refuses a name registered twice, and names both extensions" do
    expect {
      Scenarist.build do |config|
        config.use FirstTeam::Ping
        config.use SecondTeam::Ping
      end
    }.to raise_error(Scenarist::ConfigurationError, "action `ping` is already registered by FirstTeam::Ping (second: SecondTeam::Ping)")
  end

  {
    "option" => ->(config) { config.option("raw") },
    "key" => ->(config) { config.key("tenant") },
    "matcher" => ->(config) { config.matcher("~any", project: ->(*) {}) },
    "format" => ->(config) { config.format("code", /x/) },
    "resolver" => ->(config) { config.resolver("@", resolve: ->(*) {}) },
    "kind" => ->(config) { config.kind("table") }
  }.each do |registry, register|
    it "refuses a second #{registry} of the same name" do
      expect {
        Scenarist.build do |config|
          register.call(config)
          register.call(config)
        end
      }.to raise_error(Scenarist::ConfigurationError, /\A#{registry} `.+` is already registered by the configuration/)
    end
  end

  it "lets extensions share an option they declare as shared, and keeps the first declaration" do
    config = Scenarist.build do |each_config|
      each_config.option("raw", shared: true, resolve: false)
      each_config.option("raw", shared: true)
    end

    expect(config.options["raw"].resolve).to be(false)
    expect { Scenarist.build { |each_config| 2.times { each_config.option("raw", shared: each_config.options.key?("raw")) } } }
      .to raise_error(Scenarist::ConfigurationError, /option `raw` is already registered/)
  end

  it "keeps `$` for the references of the core" do
    expect { Scenarist.build { |config| config.resolver("$", resolve: ->(*) {}) } }
      .to raise_error(Scenarist::ConfigurationError, "resolver `$` belongs to the core")
  end

  it "refuses an extension without `install`" do
    expect { Scenarist.build { |config| config.use Object.new } }
      .to raise_error(Scenarist::ConfigurationError, /is not an extension: it has no `install\(configuration\)`/)
  end

  it "builds an extension class with its settings, and gives it back by class" do
    extension = Class.new do
      attr_reader :greeting

      def initialize(greeting:) = @greeting = greeting

      def install(_config) = nil
    end
    config = Scenarist.build { |each_config| each_config.use extension, greeting: "hello" }

    expect(config.extension(extension).greeting).to eq("hello")
  end

  it "registers nothing once it is built" do
    config = Scenarist.build { |each_config| each_config.use Scenarist::Standard }

    expect { config.action("late", call: ->(*) {}) }.to raise_error(FrozenError)
    expect { config.before_step {} }.to raise_error(FrozenError)
    expect { config.policy {} }.to raise_error(FrozenError)
  end

  it "runs hooks in registration order" do
    config = Scenarist.build do |each_config|
      each_config.before_step { :first }
      each_config.before_step { :second }
    end

    expect(config.hooks(:before_step).map(&:call)).to eq(%i[first second])
  end

  describe "#allowed_options" do
    let(:config) do
      Scenarist.build do |each_config|
        each_config.action "read", tags: [:http], takes: %w[raw], call: ->(*) {}
        each_config.action "wait", binds: false, call: ->(*) {}
        each_config.option "raw"
        each_config.option "token", on: [:http]
        each_config.option "note", on: :all
        each_config.option "as", on: ->(action) { action.binds != false }
        each_config.option "only_wait", on: ["wait"]
      end
    end

    it "gives the options an action takes, and the ones attached to its name, its tags or every action" do
      expect(config.allowed_options(config.actions["read"], nil, nil)).to eq(%w[raw token note as])
      expect(config.allowed_options(config.actions["wait"], nil, nil)).to eq(%w[note only_wait])
    end
  end

  describe "the registered configurations" do
    it "gives a file to the configuration with the longest root, by its pattern" do
      root = File.expand_path("../sample", __dir__)

      expect(Scenarist.configuration_for("#{root}/scenarios/orders.yml").name).to eq(:sample)
      expect(Scenarist.configuration_for("#{root}/scenarios/canaries/travel.yml").name).to eq(:sample)
      expect(Scenarist.configuration_for("#{root}/other_team/greeting.scenario.yaml").name).to eq(:other_team)
      expect(Scenarist.configuration_for("#{root}/actions.yml")).to be_nil
      expect(Scenarist.configuration_for("#{root}/other_team/notes.yml")).to be_nil
    end

    it "refuses a second configuration of the same name" do
      expect { Scenarist.configure(:sample, root: "elsewhere") {} }
        .to raise_error(Scenarist::ConfigurationError, "configuration `sample` is already registered")
    end
  end
end
