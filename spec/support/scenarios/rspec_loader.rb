# frozen_string_literal: true

module Scenarios
  # Lets RSpec load a scenario file like a spec file: `rspec path/to/scenario.yml`
  # defines one example group named after the file. The group's location is the
  # YAML file, so its example reruns with `rspec path/to/scenario.yml[1:1]`, and
  # parallel_rspec and knapsack_pro time it like a spec file. Other YAML files
  # matched by the pattern of .rspec (fixtures) are left alone.
  module RSpecLoader
    SUFFIX = ".yml"
    DIRECTORY = "/spec/scenarios/"

    private

    def load(file, *)
      return super unless file.end_with?(SUFFIX)
      return unless File.expand_path(file).include?(DIRECTORY)

      name = RSpec::Core::Metadata.relative_path(file).delete_prefix("./spec/scenarios/").delete_suffix(SUFFIX)
      RSpec.describe(name, :scenario, caller: ["#{File.expand_path(file)}:1"]) { scenario_examples(file) }
    end
  end
end

RSpec::Core::Configuration.prepend(Scenarios::RSpecLoader)
