# frozen_string_literal: true

require "tmpdir"

RSpec.describe Scenarist::Cache do
  let(:root) { Dir.mktmpdir }
  let(:dir) { File.join(root, "cache") }
  let(:dependency) { File.join(root, "words.txt") }
  let(:value) { ["open"] }
  let(:path) { File.join(root, "scenarios", "orders.yml") }
  let(:config) { build }

  def build(depends_on: [dependency, -> { value }])
    Scenarist.build(:cached, root: File.join(root, "scenarios"), cache: {dir:, depends_on:}) do |each_config|
      each_config.use Scenarist::Standard
      each_config.option("code", on: :all, resolve: false, apply: ->(step, _value) { step.with(options: {"code" => -> {}}) })
    end
  end

  def entries
    Dir.exist?(dir) ? Dir.children(dir) : []
  end

  before do
    FileUtils.mkdir_p(File.dirname(path))
    File.write(dependency, "one")
    File.write(path, "tests:\n  - description: first\n    steps: [{ value: { value: 1 }, as: one }]\n  - description: second\n    steps: [{ value: { value: 2 } }]\n")
  end

  after { FileUtils.rm_rf(root) }

  it "keeps the scenarios of a file, and reads them back without a parse" do
    parsed = config.loader.parse_all(path)

    expect(config.load_all(path)).to eq(parsed)
    expect(entries.size).to eq(1)

    allow(config.loader).to receive(:parse_all)
    again = config.load_all(path)

    expect(again).to eq(parsed)
    expect(again.map(&:config)).to all(be(config))
    expect(config.loader).not_to have_received(:parse_all)

    runner = Scenarist::Runner.new(again.first)
    runner.run

    expect(runner.context.bindings).to eq("one" => 1)
  end

  it "loads a file again when its content, a file it depends on or a value it depends on changes" do
    config.load_all(path)
    File.write(path, "description: other\n")

    expect(config.load_all(path).map(&:description)).to eq(["other"])
    expect(entries.size).to eq(2)

    File.write(dependency, "two")
    build.load_all(path)
    value << "closed"
    build.load_all(path)

    expect(entries.size).to eq(4)
  end

  it "keeps nothing for a file outside the root, an invalid file, or steps that hold code" do
    outside = scenario_file("description: outside\n")

    expect(config.load_all(outside).map(&:description)).to eq(["outside"])

    File.write(path, "description: x\nother: 1\n")

    expect { config.load_all(path) }.to raise_error(Scenarist::InvalidScenario)

    File.write(path, "description: x\nsteps: [{ value: { value: 1 }, code: true }]\n")

    expect(config.load_all(path).first.steps.first.options["code"]).to be_a(Proc)
    expect(entries).to be_empty
  end

  it "ignores an entry it cannot read" do
    config.load_all(path)
    File.write(File.join(dir, entries.first), "not an entry")

    expect(config.load_all(path).map(&:description)).to eq(%w[first second])
  end

  it "refuses a dependency that matches no file" do
    config = build(depends_on: [File.join(root, "missing/*.rb")])

    expect { config.load_all(path) }.to raise_error(Scenarist::ConfigurationError, %r{the cache depends on `.*missing/\*\.rb`, which matches no file})
  end

  it "is off without a `cache`" do
    config = Scenarist.build(:plain, root: File.join(root, "scenarios")) { |each_config| each_config.use Scenarist::Standard }

    expect(config.cache).to be_nil
    expect(config.load_all(path).size).to eq(2)
    expect(entries).to be_empty
  end
end
