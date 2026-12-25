# frozen_string_literal: true

RSpec.describe Scenarist::Adapters::RSpec do
  let(:sample) { File.expand_path("../sample", __dir__) }

  it "gives RSpec the scenario files of every configuration under a directory, and no other file" do
    files = RSpec.configuration.send(:gather_directories, sample)

    expect(files).to include("#{sample}/scenarios/orders.yml", "#{sample}/scenarios/canaries/travel.yml",
      "#{sample}/other_team/greeting.scenario.yaml")
    expect(files).not_to include("#{sample}/actions.yml")
  end

  it "leaves alone a file with the suffix of a configuration that no configuration owns" do
    allow(RSpec).to receive(:describe)

    expect(RSpec.configuration.send(:load, "#{sample}/actions.yml")).to be_nil
    expect(RSpec).not_to have_received(:describe)
  end

  it "defines one example per scenario, located in the file, with its tags and the metadata of its keys" do
    examples = []
    group = Class.new { define_singleton_method(:it) { |description, *tags, **metadata| examples << [description, tags, metadata] } }
    path = "#{sample}/scenarios/orders.yml"

    described_class.define_examples(group, Scenarist.configuration_for(path), path)

    expect(examples).to eq([
      ["creates, ships and deletes orders", [:orders], {caller: ["#{path}:1"], aggregate_failures: false, tenant: "globex"}]
    ])
  end

  it "names the group after the path of the file under the root of its configuration" do
    allow(RSpec).to receive(:describe)
    path = "#{sample}/scenarios/canaries/travel.yml"

    described_class.define_group(Scenarist.configuration_for(path), path)

    expect(RSpec).to have_received(:describe).with("canaries/travel", :scenario, caller: ["#{path}:1"])
  end

  it "reports a failed check as an expectation failure of the example" do
    config = Scenarist.build do |each_config|
      each_config.adapter = described_class.adapter
      each_config.use Scenarist::Standard
    end
    scenario = load_scenario(config, "description: x\nsetup:\n  a: { type: value, value: 1 }\nsteps:\n  - expect: { $a: 2 }\n")

    expect { Scenarist::Runner.run(scenario, host: self) }
      .to raise_error(RSpec::Expectations::ExpectationNotMetError, /\$a does not match.\nExpected: 2\nActual:   1/)
  end
end
