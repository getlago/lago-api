# frozen_string_literal: true

# The specs of the library run without the application that hosts it: `cd gems/scenarist && bundle exec rspec`.
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))

require "scenarist"
require "scenarist/adapters/rspec"
require "tempfile"
require_relative "sample/sample"

# Writes a scenario to a file for a spec, and removes it after the example.
module ScenarioFiles
  def scenario_file(yaml, suffix: ".yml")
    file = Tempfile.new(["scenario", suffix])
    file.write(yaml)
    file.close
    (@scenario_files ||= []) << file
    file.path
  end

  def load_scenario(config, yaml)
    config.load(scenario_file(yaml))
  end

  # Runs a scenario with the plain adapter: a failed check raises Scenarist::Failure.
  def run_scenario(config, yaml, host: nil)
    Scenarist::Runner.run(load_scenario(config, yaml), host:)
  end

  def self.included(group)
    group.after { @scenario_files&.each(&:unlink) }
  end
end

RSpec.configure do |config|
  config.expect_with(:rspec) { |expectations| expectations.include_chain_clauses_in_custom_matcher_descriptions = true }
  config.disable_monkey_patching!
  config.order = :random

  config.include ScenarioFiles
  config.before { Sample::App.reset }
end
