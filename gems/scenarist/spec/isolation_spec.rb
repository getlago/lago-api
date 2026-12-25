# frozen_string_literal: true

require "fileutils"
require "open3"
require "prism"
require "rbconfig"
require "tmpdir"

# The core is the files `require "scenarist"` loads. It uses the Ruby standard library only: no test
# framework, no web framework, no application. Each extension is one more file that can be left out.
RSpec.describe "The isolation of the core" do # rubocop:disable RSpec/DescribeClass
  lib = File.expand_path("../lib", __dir__)
  extensions = {
    "standard" => ["steps:\n  - get: orders\n    expect: []\n", /`get` does not take \["expect"\]/],
    "http" => ["steps:\n  - get: orders\n", /must have exactly one action: \["get"\]/],
    "jobs" => nil,
    "time_travel" => ["at: \"2030-01-01T00:00:00Z\"\n", /unknown keys \["at"\]/],
    "notifications" => ["steps:\n  - notifications\n", /must have exactly one action: \["notifications"\]/],
    "builders" => ["setup:\n  first: order\n", /unknown action `order`/],
    "catalog" => ["steps:\n  - get_orders\n", /must have exactly one action: \["get_orders"\]/],
    "tenants" => ["tenant: { name: acme }\n", /unknown keys \["tenant"\]/],
    "shipping" => ["steps:\n  - ship_order: first\n", /must have exactly one action: \["ship_order"\]/],
    "matchers" => ["steps:\n  - get: orders\n    expect: { ~between: [1, 2] }\n", /`~between` must be one of/],
    "smoke" => ["kind: smoke\npaths: [orders]\n", /unknown keys \["paths"\]/]
  }

  # Runs Ruby without Bundler and without any gem of the bundle.
  def ruby(script, *arguments)
    Open3.capture2e({"RUBYOPT" => nil, "RUBYLIB" => nil, "BUNDLE_GEMFILE" => nil}, RbConfig.ruby, "--disable-gems", "-e", script, *arguments)
  end

  # The constants a file reads, by their first name: `Foo` for `Foo::Bar` and `::Foo`.
  def constants(file)
    names = []
    visit = lambda do |node|
      case node
      when Prism::ConstantReadNode then names << node.name
      when Prism::ConstantPathNode
        root = node
        root = root.parent while root.is_a?(Prism::ConstantPathNode) && root.parent
        names << root.name if root.is_a?(Prism::ConstantReadNode) || root.is_a?(Prism::ConstantPathNode)
        next
      end
      node.compact_child_nodes.each(&visit)
    end
    visit.call(Prism.parse_file(file).value)
    names.uniq
  end

  let(:core_files) do
    output, status = ruby("$LOAD_PATH.unshift(ARGV[0]); require 'scenarist'; puts $LOADED_FEATURES.select { |file| file.start_with?(ARGV[0]) }", lib)
    status.success? ? output.split("\n") : raise(output)
  end

  it "loads with the Ruby standard library only, and reads no constant that it does not define" do
    expect(core_files.size).to be > 10
    expect(core_files).not_to include(a_string_matching(/rspec|http|graphql|jobs|time_travel|catalog|builders|active_record/))

    referenced = core_files.flat_map { |file| constants(file) }.uniq
    script = <<~RUBY
      $LOAD_PATH.unshift(ARGV[0])
      require "scenarist"
      spaces = [Object, Scenarist]
      walk = ->(space) { space.constants(false).map { |name| space.const_get(name) }.grep(Module).each { |inner| spaces << inner; walk.(inner) } }
      walk.(Scenarist)
      puts ARGV[1].split(",").reject { |name| spaces.any? { |space| space.const_defined?(name, false) } }
    RUBY
    output, status = ruby(script, lib, referenced.join(","))

    expect(status).to be_success, output
    expect(output.split("\n")).to be_empty, "the core reads constants it does not define: #{output}"
  end

  it "names no application, and no host but example ones" do
    files = Dir[File.expand_path("../**/*", __dir__)].select { |file| File.file?(file) } - [__FILE__]
    hosts = files.flat_map { |file| File.read(file).scan(%r{https?://([\w.-]+)}).flatten }.uniq

    expect(files.select { |file| File.read(file).match?(/lago/i) }).to be_empty
    expect(hosts - %w[127.0.0.1 hooks.example.test]).to be_empty
  end

  it "runs a scenario without a test framework" do
    script = <<~RUBY
      $LOAD_PATH.unshift(ARGV[0])
      require "scenarist"
      config = Scenarist.build { |each_config| each_config.use Scenarist::Standard }
      File.write(ARGV[1], "description: x\\nsetup:\\n  a: { type: value, value: 1 }\\nsteps:\\n  - expect: { $a: 2 }\\n")
      begin
        Scenarist::Runner.run(config.load(ARGV[1]))
      rescue Scenarist::Failure => e
        puts e.message
      end
      puts defined?(RSpec).inspect
    RUBY
    output, status = Dir.mktmpdir { |directory| ruby(script, lib, File.join(directory, "scenario.yml")) }

    expect(status).to be_success, output
    expect(output).to eq("$a does not match.\nExpected: 2\nActual:   1\nnil\n")
  end

  Dir[File.join(lib, "scenarist", "*.rb")].map { |file| File.basename(file, ".rb") }.sort.each do |name|
    next if %w[errors registry step configuration lines references matching loader context runner].include?(name)

    it "loads the core and the other extensions without the file of `#{name}`" do
      Dir.mktmpdir do |directory|
        FileUtils.cp_r(lib, directory)
        copy = File.join(directory, "lib")
        FileUtils.rm_rf([File.join(copy, "scenarist", "#{name}.rb"), File.join(copy, "scenarist", name)])
        File.write(File.join(copy, "scenarist.rb"), File.read(File.join(copy, "scenarist.rb")).sub(%r{^require_relative "scenarist/#{name}"\n}, ""))
        script = "$LOAD_PATH.unshift(ARGV[0]); require 'scenarist'; Dir[File.join(ARGV[0], 'scenarist', '*.rb')].sort.each { |file| require file }; puts 'loaded'"
        output, status = Open3.capture2e(RbConfig.ruby, "-e", script, copy)

        expect(status).to be_success, output
        expect(output).to end_with("loaded\n")
      end
    end
  end

  extensions.each do |name, (yaml, message)|
    it "refuses at load time, by name, a file that uses what `#{name}` declares when it is left out" do
      config = Sample.build(except: [name.to_sym])

      expect(Sample::EXTENSIONS).to include(name.to_sym)
      next unless yaml

      expect { load_scenario(config, "description: x\n#{yaml}") }.to raise_error(Scenarist::InvalidScenario, message)
      expect { load_scenario(Sample.build, "description: x\n#{yaml}") }.not_to raise_error
    end
  end
end
