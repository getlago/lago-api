# frozen_string_literal: true

require "rails_helper"

RSpec.describe Scenarios do
  # Writes the YAML to a file, after the comment line every scenario starts with.
  def scenario_file(yaml, comment: "# What the scenario checks.\n")
    file = Tempfile.new(["scenario", ".yml"])
    file.write(comment + yaml)
    file.close
    files << file
    file.path
  end

  let(:files) { [] }

  after { files.each(&:unlink) }

  describe "Loader.load" do
    subject(:scenario) { Scenarios::Loader.load(path) }

    let(:path) { scenario_file(yaml) }

    context "with a valid file" do
      let(:yaml) do
        <<~YAML
          kind: flow
          description: creates a plan
          organization:
            feature_flags: [product_catalog]
          given:
            customer:
            seats: { type: feature, organization: $organization }
          steps:
            - post: plans
              body: { plan: { code: $seats.code } }
              as: created
            - organization: { feature_flags: [] }
            - activity_logs
            - expect:
                $created: { code: seats, created_at: { ~time: "@now" } }
        YAML
      end

      it "returns the given resources, then the steps" do
        expect(scenario).to have_attributes(
          description: "creates a plan",
          organization: {"feature_flags" => ["product_catalog"]},
          api_version: 1,
          given_size: 2,
          activity_logs: true,
          pins: nil
        )
        expect(scenario.steps.map { it.values_at("action", "name", "line") }).to eq([
          ["customer", "customer", 7],
          ["feature", "seats", 8],
          ["post", "created", 10],
          ["organization", nil, 13],
          ["activity_logs", "activity_logs", 14],
          ["expect", nil, 15]
        ])
        # The builder defaults are merged under the attributes.
        expect(scenario.steps.second["args"]).to eq({"code" => "seats", "name" => "seats", "privileges" => []})
        expect(scenario.steps.second["options"]).to eq({"organization" => "$organization"})
      end
    end

    context "without a comment on the first line" do
      let(:path) { scenario_file("kind: flow\ndescription: x\n", comment: "") }

      it "raises" do
        expect { scenario }.to raise_error(Scenarios::InvalidScenario, /:1: the file must start with a comment/)
      end
    end

    {
      "an unknown top-level key" => ["kind: flow\ndescription: x\nother: 1\n", %r{:1: unknown keys \["other"\]}],
      "an unknown kind" => ["kind: other\ndescription: x\n", /`kind` must be one of flow/],
      "an unknown feature flag" => [
        "kind: flow\ndescription: x\norganization: { feature_flags: [unknown] }\n", /`feature_flags` takes a list of/
      ],
      "an unknown sandbox key" => [
        "kind: flow\ndescription: x\norganization: { sandbox: { premium: true } }\n", /`sandbox` takes feature_flags/
      ],
      "an unknown action" => ["kind: flow\ndescription: x\nsteps:\n  - fly: away\n", /:5: step 1 must have exactly one action/],
      "an unknown option" => [
        "kind: flow\ndescription: x\nsteps:\n  - get: plans\n    variables: {}\n", /:5: step 1 \(get\): `get` does not take/
      ],
      "a reference bound later" => [
        "kind: flow\ndescription: x\nsteps:\n  - get: plans/$plan.code\n  - get: plans\n    as: plan\n",
        /:5: step 1 \(get\): `\$plan.code`: no resource or step is bound as `plan` before/
      ],
      "a sandbox reference without a sandbox" => [
        "kind: flow\ndescription: x\nsteps:\n  - get: plans\n    organization: $sandbox\n",
        /no resource or step is bound as `sandbox` before/
      ],
      "an organization option that is not an organization" => [
        "kind: flow\ndescription: x\ngiven:\n  pro: plan\nsteps:\n  - get: plans\n    organization: $pro\n",
        /`organization` takes \$organization or \$sandbox/
      ],
      "an organization on a membership" => [
        "kind: flow\ndescription: x\norganization: { sandbox: {} }\ngiven:\n  member: { type: membership, organization: $sandbox }\n",
        /a `membership` is also a member of the sandbox/
      ],
      "an organization step with a key it cannot change" => [
        "kind: flow\ndescription: x\nsteps:\n  - organization: { premium: true }\n",
        /`organization` takes feature_flags, premium_integrations, self_serve/
      ],
      "an invalid time" => ["kind: flow\ndescription: x\nsteps:\n  - travel: \"@later\"\n", /invalid time `@later`/],
      "a webhook pattern that matches no type" => [
        "kind: flow\ndescription: x\nsteps:\n  - webhooks: { types: [unknown.*] }\n", /`unknown.\*` matches no webhooks type/
      ],
      "an unknown permission" => [
        "kind: flow\ndescription: x\nsteps:\n  - graphql: query { x }\n    permissions: [unknown:read]\n",
        /`permissions` takes a list of config\/permissions.yml permissions/
      ],
      "an unknown format" => [
        "kind: flow\ndescription: x\ngiven:\n  id: { type: value, value: x }\nsteps:\n  - expect:\n      $id: { ~format: other }\n",
        /unknown format `other`/
      ],
      "an inline expect next to an error" => [
        "kind: flow\ndescription: x\nsteps:\n  - get: features\n    error: { status: 404 }\n    expect: []\n",
        /a step with `error` binds nothing: it takes no `expect`/
      ],
      "an inline expect on a step that takes none" => [
        "kind: flow\ndescription: x\nsteps:\n  - travel: \"@now+1d\"\n    expect: x\n",
        /`travel` does not take \["expect"\]/
      ],
      "an inline expect that refers to its own step" => [
        "kind: flow\ndescription: x\nsteps:\n  - get: features\n    as: list\n    expect: $list\n",
        /`\$list`: no resource or step is bound as `list` before/
      ],
      "an unknown matcher in an inline expect" => [
        "kind: flow\ndescription: x\nsteps:\n  - webhooks:\n    expect: [{ ~exat: x }]\n",
        /`~exat` must be one of/
      ],
      "an unknown matcher" => [
        "kind: flow\ndescription: x\ngiven:\n  id: { type: value, value: x }\nsteps:\n  - expect:\n      $id: { ~exat: x }\n",
        /`~exat` must be one of ~unordered, ~exact, ~not, ~format, ~time, ~decimal, ~json, alone in its hash/
      ],
      "a matcher next to other keys" => [
        "kind: flow\ndescription: x\ngiven:\n  id: { type: value, value: x }\nsteps:\n  - expect:\n      $id: { ~not: x, code: y }\n",
        /`~not` must be one of .*, alone in its hash/
      ],
      "a pin that is not a bug id" => ["kind: flow\ndescription: x\npins: [the bug]\n", /`pins` must be a list of bug ids/],
      "a canary that pins a bug" => [
        "kind: flow\ndescription: x\npins: [BUG-1]\ncanary: { guards: x, fails_with: y }\n", /a canary cannot pin a bug/
      ]
    }.each do |case_name, (yaml, message)|
      context "with #{case_name}" do
        let(:yaml) { yaml }

        it "raises with the line" do
          expect { scenario }.to raise_error(Scenarios::InvalidScenario, message)
        end
      end
    end

    context "with pins numbered per area" do
      let(:yaml) { "kind: flow\ndescription: x\npins: [BUG-1, BUG-PLANS-2, BUG-CATALOG-PLANS-3]\n" }

      it "keeps the pins" do
        expect(scenario.pins).to eq(%w[BUG-1 BUG-PLANS-2 BUG-CATALOG-PLANS-3])
      end
    end
  end

  describe "ClassMethods#scenario_examples" do
    # Records the examples the group would define.
    let(:examples) { [] }
    let(:group) do
      recorded = examples
      Class.new do
        extend Scenarios::ClassMethods

        define_singleton_method(:it) { |description, *tags, **metadata| recorded << [description, tags, metadata] }
      end
    end

    let(:path) { scenario_file("kind: flow\ndescription: finds a bug\ntags: [slow]\npins: [BUG-PLANS-1]\n") }

    it "defines one pending example for a pinned scenario, located in the file" do
      group.scenario_examples(path)

      expect(examples).to eq([[
        "finds a bug", [:slow],
        {caller: ["#{File.expand_path(path)}:1"], aggregate_failures: false, pending: "Known failure: BUG-PLANS-1"}
      ]])
    end
  end

  describe "RSpecLoader" do
    it "gives the scenario files of a directory to RSpec" do
      files = RSpec.configuration.send(:gather_directories, Rails.root.join("spec/scenarios").to_s)

      expect(files).to include(Rails.root.join("spec/scenarios/canaries/equality.yml").to_s)
      expect(files.grep(/\.yml\z/)).to all(include("/spec/scenarios/"))
    end
  end

  describe "Runner matchers" do
    subject(:runner) { Class.new { include Scenarios::Runner }.new }

    def project(actual, expected)
      runner.send(:project, actual, expected)
    end

    {
      "a partial hash" => [{"a" => 1, "b" => 2}, {"a" => 1}, {"a" => 2, "b" => 3}, {"a" => 2}],
      "a list in order" => [[1, 2], [1, 2], [2, 1], [2, 1]],
      "~unordered" => [[1, 2], {"~unordered" => [2, 1]}, [1, 3], [1, 3]],
      "~exact" => [{"a" => 1}, {"~exact" => {"a" => 1}}, {"a" => 1, "b" => 2}, {"a" => 1, "b" => 2}],
      "exact in a nested hash" => [
        {"a" => {"b" => 1}}, {"~exact" => {"a" => {"b" => 1}}},
        {"a" => {"b" => 1, "c" => 2}}, {"a" => {"b" => 1, "c" => 2}}
      ],
      "unordered inside exact" => [
        {"v" => [{"a" => 1}]}, {"~exact" => {"v" => {"~unordered" => [{"a" => 1}]}}},
        {"v" => [{"a" => 1, "b" => 2}]}, {"v" => [{"a" => 1, "b" => 2}]}
      ],
      "an empty hash inside exact" => [{"m" => {}}, {"~exact" => {"m" => {}}}, {"m" => {"x" => 1}}, {"m" => {"x" => 1}}],
      "~not" => ["active", {"~not" => "pending"}, "pending", "pending"],
      "~format" => ["2026-01-01", {"~format" => "date"}, "2026-01-01T00:00:00Z", "2026-01-01T00:00:00Z"],
      "~time" => ["2026-01-01T00:00:00Z", {"~time" => "2026-01-01T00:00:00.000000Z"}, "2026-01-01T00:00:01Z", "2026-01-01T00:00:01Z"],
      "~decimal" => ["1550.0", {"~decimal" => 1550}, "1550.5", "1550.5"],
      "~json" => ['{"a": 1, "b": 2}', {"~json" => {"a" => 1}}, '{"a": 2}', {"a" => 2}],
      "a plain key named like a matcher" => [{"format" => "pdf"}, {"format" => "pdf"}, {"format" => "csv"}, {"format" => "csv"}]
    }.each do |matcher, (matching, expected, other, projected)|
      it "matches #{matcher}" do
        expect(project(matching, expected)).to eq(expected)
        expect(project(other, expected)).to eq(projected)
      end
    end

    it "marks a missing key" do
      expect(project({"a" => 1}, {"b" => nil})).to eq({"b" => "<missing>"})
      expect(project({"a" => 1}, {"~exact" => {"a" => 1, "b" => nil}})).to eq({"a" => 1, "b" => "<missing>"})
    end

    it "compares a time to the second" do
      expect(project("2026-01-01T00:00:00.900000Z", {"~time" => "2026-01-01T00:00:00Z"})).to eq({"~time" => "2026-01-01T00:00:00Z"})
    end
  end
end
