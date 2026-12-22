# frozen_string_literal: true

module Scenarios
  # Lets RSpec load a scenario file like a spec file: `rspec path/to/scenario.yml`
  # defines one example group named after the file. The group's location is the
  # YAML file, so its example reruns with `rspec path/to/scenario.yml[1:1]`, and
  # parallel_rspec and knapsack_pro time it like a spec file. Other YAML files
  # given to RSpec (fixtures) are left alone.
  #
  # A directory given to RSpec (`rspec`, `rspec spec/scenarios`, or the files
  # `rspec --only-failures` picks among them) also gives its scenario files,
  # so a failed scenario reruns like a failed spec.
  module RSpecLoader
    SUFFIX = ".yml"
    DIRECTORY = "/spec/scenarios/"

    private

    def gather_directories(path)
      scenarios = Dir[File.join(File.expand_path(path), "**", "*#{SUFFIX}")].select { scenario_file?(it) }
      super + scenarios.sort
    end

    def scenario_file?(file)
      File.expand_path(file).include?(DIRECTORY)
    end

    def load(file, *)
      return super unless file.end_with?(SUFFIX)
      return unless scenario_file?(file)

      name = RSpec::Core::Metadata.relative_path(file).delete_prefix("./spec/scenarios/").delete_suffix(SUFFIX)
      RSpec.describe(name, :scenario, caller: ["#{File.expand_path(file)}:1"]) { scenario_examples(file) }
    end
  end
end

RSpec::Core::Configuration.prepend(Scenarios::RSpecLoader)
