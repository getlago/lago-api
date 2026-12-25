# frozen_string_literal: true

require "rspec/core"
require "rspec/expectations"

module Scenarist
  module Adapters
    # RSpec as the test framework: RSpec loads the scenario files of each registered configuration like
    # spec files, and a failed check is an RSpec expectation failure.
    #
    # `rspec path/to/scenario.yml` defines one example group named after the file, with one example per
    # scenario of the file. The location of the group is the file, so its examples rerun with
    # `rspec path/to/scenario.yml[1:1]` and parallel runners time it like a spec file. A directory given
    # to RSpec also gives its scenario files. Other files with the same suffix are left alone.
    module RSpec
      class Adapter
        def failure_class
          ::RSpec::Expectations::ExpectationNotMetError
        end

        def aggregate(host, label, &block)
          host.aggregate_failures(label, &block)
        end

        def fail(_host, message, expected: nil, actual: nil)
          ::RSpec::Expectations.fail_with(message, expected, actual)
        end

        def abort(message)
          raise failure_class, message
        end

        def relative_path(file)
          ::RSpec::Core::Metadata.relative_path(file)
        end
      end

      # Prepended to RSpec::Core::Configuration.
      module Loader
        private

        def gather_directories(path)
          super + Scenarist::Adapters::RSpec.files_under(path)
        end

        def load(file, *)
          return super unless Scenarist::Adapters::RSpec.suffix?(file)

          configuration = Scenarist.configuration_for(file)
          Scenarist::Adapters::RSpec.define_group(configuration, file) if configuration
        end
      end

      class << self
        def adapter
          @adapter ||= Adapter.new
        end

        def install
          ::RSpec::Core::Configuration.prepend(Loader) unless ::RSpec::Core::Configuration < Loader
        end

        # Whether a file has the suffix of the scenario files of a configuration.
        def suffix?(file)
          Scenarist.configurations.each_value.any? { |configuration| file.end_with?(configuration.suffix) }
        end

        def files_under(path)
          Scenarist.configurations.each_value.flat_map do |configuration|
            Dir[File.join(File.expand_path(path), "**", "*#{configuration.suffix}")].select { |file| configuration.owns?(file) }
          end.uniq.sort
        end

        def define_group(configuration, file)
          name = File.expand_path(file).delete_prefix("#{configuration.root}/").delete_suffix(configuration.suffix)
          ::RSpec.describe(name, *configuration.tags, caller: ["#{File.expand_path(file)}:1"]) do
            Scenarist::Adapters::RSpec.define_examples(self, configuration, file)
          end
        end

        # One example per scenario of the file. Each step aggregates its own failures, and the scenario
        # stops after a failed step.
        def define_examples(group, configuration, file)
          configuration.load_all(file).each do |scenario|
            metadata = {caller: ["#{File.expand_path(file)}:1"], aggregate_failures: false}.merge(scenario.metadata)
            group.it(scenario.description, *scenario.tags, **metadata) do
              Scenarist::Runner.run(scenario, host: self)
            end
          end
        end
      end
    end
  end
end

Scenarist::Adapters::RSpec.install
