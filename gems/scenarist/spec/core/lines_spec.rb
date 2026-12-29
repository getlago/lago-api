# frozen_string_literal: true

RSpec.describe Scenarist::Lines do
  def loaded(yaml)
    described_class.load(yaml)
  end

  it "reads every sample file as YAML.safe_load does" do
    files = Dir[File.expand_path("../sample/**/*.{yml,yaml}", __dir__)]

    expect(files.size).to be > 10
    files.each do |file|
      source = File.read(file)

      expect(loaded(source).first).to eq(YAML.safe_load(source, aliases: true)), file
    end
  end

  it "reads scalars, anchors and merge keys as YAML.safe_load does" do
    yaml = <<~YAML
      plain: [1, -2, 1.5, 1e3, 0x1f, 0o17, 1_000, true, no, ~, null, text, "1", '2', on]
      empty:
      "quoted key": { 3: three, true: yes }
      block: |
        two
        lines
      folded: >
        one
        line
      base: &base { code: a, quantity: 1 }
      copy: *base
      merged: { <<: *base, quantity: 2 }
      tagged: [!!str 12, !!map { a: 1 }, !!seq [1]]
      list:
        - &item { name: x }
        - *item
    YAML
    data, = loaded(yaml)

    expect(data).to eq(YAML.safe_load(yaml, aliases: true))
    expect(data["plain"].map(&:class)).to eq(YAML.safe_load(yaml, aliases: true)["plain"].map(&:class))
  end

  it "refuses what YAML.safe_load refuses" do
    expect { loaded("at: 2030-01-01\n") }.to raise_error(Psych::DisallowedClass)
    expect { loaded("name: :symbol\n") }.to raise_error(Psych::DisallowedClass)
    expect { loaded("value: !ruby/object:Object {}\n") }.to raise_error(Psych::DisallowedClass)
    expect { loaded("value: !ruby/array:Array [1]\n") }.to raise_error(Psych::DisallowedClass)
    expect { loaded("value: !ruby/regexp /a/\n") }.to raise_error(Psych::DisallowedClass)
    expect { loaded("copy: *missing\n") }.to raise_error(Psych::AnchorNotDefined)
    expect { loaded("a: [1\n") }.to raise_error(Psych::SyntaxError)
  end

  it "gives the line of a mapping entry by its key, and of a list item by its own line" do
    _, lines = loaded(<<~YAML)
      # A comment.
      description: x
      setup:
        first: order
        second:
          type: order
      steps:
        - get: orders
          expect: []
        - { post: orders,
            body: {} }
        -
          delete: orders/1
    YAML

    expect(lines.at).to eq(1)
    expect([lines.at("description"), lines.at("setup"), lines.at("setup", "first"), lines.at("setup", "second", "type")]).to eq([2, 3, 4, 6])
    expect([lines.at("steps", 0), lines.at("steps", 0, "expect"), lines.at("steps", 1), lines.at("steps", 1, "body"), lines.at("steps", 2)]).to eq([8, 9, 10, 11, 13])
    expect([lines.at("steps", 5), lines.at("steps", "get"), lines.at("setup", 0), lines.at("description", "x")]).to eq([nil, nil, nil, nil])
  end

  it "holds no data and no line for an empty text" do
    data, lines = loaded("# Only a comment.\n")

    expect(data).to be_nil
    expect(lines.at("steps")).to be_nil
  end
end
