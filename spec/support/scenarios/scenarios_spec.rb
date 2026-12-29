# frozen_string_literal: true

require "rails_helper"

RSpec.describe Scenarios do
  let(:config) { described_class.configuration }
  let(:files) { [] }
  let(:catalog) { config.extension(Scenarist::Catalog) }

  # A step as a hash of what it holds.
  def step_hash(step)
    step.to_h.compact.transform_keys(&:to_s)
  end

  # Writes the YAML to a file, after the comment line every scenario starts with.
  def scenario_file(yaml, comment: "# What the scenario checks.\n")
    file = Tempfile.new(["scenario", ".yml"])
    file.write(comment + yaml)
    file.close
    files << file
    file.path
  end

  after { files.each(&:unlink) }

  describe "load" do
    subject(:scenario) { config.load(path) }

    let(:path) { scenario_file(yaml) }

    context "with a valid file" do
      let(:yaml) do
        <<~YAML
          kind: flow
          description: creates a plan
          organization:
            feature_flags: [product_catalog]
          setup:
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

      it "returns the setup resources, then the steps" do
        expect(scenario).to have_attributes(description: "creates a plan", setup_size: 2)
        expect(scenario.keys).to include("organization" => {"feature_flags" => ["product_catalog"]}, "api_version" => 1, "pins" => nil)
        expect(scenario.steps.map { [it.action, it.name, it.line] }).to eq([
          ["post", "customer", 7],
          ["post", "seats", 8],
          ["post", "created", 10],
          ["organization", nil, 13],
          ["activity_logs", "activity_logs", 14],
          ["expect", nil, 15]
        ])
        # A builder is a POST of its attributes, over its defaults.
        expect(scenario.steps.second).to have_attributes(
          args: "/api/v1/features",
          label: "setup seats (feature)",
          options: {"organization" => "$organization", "response_root" => "feature",
                    "body" => {"feature" => {"code" => "seats", "name" => "seats", "privileges" => []}}}
        )
      end
    end

    context "with steps that use actions of actions.yml" do
      let(:yaml) do
        <<~YAML
          kind: flow
          description: uses actions
          api_version: 2
          setup:
            customer:
          steps:
            - create_contract: { external_id: ctr, external_customer_id: $customer.external_id }
              expect: { status: active }
            - update_contract: { external_id: $create_contract.external_id, name: Renamed }
              as: renamed
            - get_contract_entitlements: { external_id: ctr, per_page: 1 }
            - update_contract_entitlement:
                contractId: $create_contract.lago_id
                entitlement: { featureCode: seats }
              permissions: [contracts:update]
        YAML
      end

      it "expands them into REST and graphql steps bound under their name" do
        expect(scenario.steps.drop(1).map { step_hash(it).except("line") }).to eq([
          {"action" => "post", "args" => "/api/v2/contracts", "name" => "create_contract",
           "label" => "step 1 (create_contract)",
           "options" => {"expect" => {"status" => "active"}, "response_root" => "contract",
                         "body" => {"contract" => {"external_id" => "ctr", "external_customer_id" => "$customer.external_id"}}}},
          {"action" => "put", "args" => "/api/v2/contracts/$create_contract.external_id", "name" => "renamed",
           "label" => "step 2 (update_contract)",
           "options" => {"response_root" => "contract", "body" => {"contract" => {"name" => "Renamed"}}}},
          {"action" => "get", "args" => "/api/v2/contracts/ctr/entitlements", "name" => "get_contract_entitlements",
           "label" => "step 3 (get_contract_entitlements)",
           "options" => {"response_root" => "contract_entitlements", "params" => {"per_page" => 1}}},
          {"action" => "graphql", "args" => catalog.entries["update_contract_entitlement"].first["graphql"],
           "name" => "update_contract_entitlement", "label" => "step 4 (update_contract_entitlement)",
           "options" => {"permissions" => ["contracts:update"],
                         "variables" => {"contractId" => "$create_contract.lago_id", "entitlement" => {"featureCode" => "seats"}}}}
        ])
      end
    end

    context "with an action defined for each api_version" do
      let(:yaml) do
        <<~YAML
          kind: flow
          description: picks the api_version
          steps:
            - get_plan_entitlements: { code: pro }
            - get_plan_entitlements: { code: pro }
              api_version: 2
            - get_contract: { external_id: ctr }
        YAML
      end

      it "runs the one of the scenario, the one the step asks for, or the only REST one" do
        expect(scenario.steps.map { [it.action, it.args] }).to eq([
          ["get", "/api/v1/plans/pro/entitlements"],
          ["get", "/api/v2/plans/pro/entitlements"],
          ["get", "/api/v2/contracts/ctr"]
        ])
      end
    end

    context "with a REST and a GraphQL action under one name" do
      let(:yaml) do
        <<~YAML
          kind: flow
          description: picks REST or GraphQL
          api_version: 2
          steps:
            - get_contract_entitlements: { external_id: ctr }
            - get_contract_entitlements: { contractId: abc }
              via: graphql
              permissions: [contracts:view]
            - get_contract_entitlements: { external_id: ctr }
              via: rest
        YAML
      end

      it "runs the REST action, and the GraphQL one with via: graphql" do
        query = catalog.entries["get_contract_entitlements"].find { it.key?("graphql") }["graphql"]
        expect(scenario.steps.map { [it.action, it.args, it.options] }).to eq([
          ["get", "/api/v2/contracts/ctr/entitlements", {"response_root" => "contract_entitlements"}],
          ["graphql", query, {"variables" => {"contractId" => "abc"}, "permissions" => ["contracts:view"]}],
          ["get", "/api/v2/contracts/ctr/entitlements", {"response_root" => "contract_entitlements"}]
        ])
      end
    end

    context "without a comment on the first line" do
      let(:path) { scenario_file("kind: flow\ndescription: x\n", comment: "") }

      it "raises" do
        expect { scenario }.to raise_error(Scenarist::InvalidScenario, /:1: the file must start with a comment/)
      end
    end

    {
      "an unknown kind" => ["kind: other\ndescription: x\n", /`kind` must be one of flow/],
      "no kind" => ["description: x\n", /`kind` must be one of flow/],
      "an unknown feature flag" => [
        "kind: flow\ndescription: x\norganization: { feature_flags: [unknown] }\n", /`feature_flags` takes a list of/
      ],
      "an unknown sandbox key" => [
        "kind: flow\ndescription: x\norganization: { sandbox: { premium: true } }\n", /`sandbox` takes feature_flags/
      ],
      "a sandbox reference without a sandbox" => [
        "kind: flow\ndescription: x\nsteps:\n  - get: plans\n    organization: $sandbox\n",
        /no resource or step is bound as `sandbox` before/
      ],
      "an organization option that is not an organization" => [
        "kind: flow\ndescription: x\nsetup:\n  pro: plan\nsteps:\n  - get: plans\n    organization: $pro\n",
        /`organization` takes \$organization or \$sandbox/
      ],
      "an organization on a membership" => [
        "kind: flow\ndescription: x\norganization: { sandbox: {} }\nsetup:\n  member: { type: membership, organization: $sandbox }\n",
        /a `membership` is also a member of the sandbox/
      ],
      "an organization step with a key it cannot change" => [
        "kind: flow\ndescription: x\nsteps:\n  - organization: { premium: true }\n",
        /`organization` takes feature_flags, premium_integrations, self_serve/
      ],
      "a webhook pattern that matches no type" => [
        "kind: flow\ndescription: x\nsteps:\n  - webhooks: { types: [unknown.*] }\n", /`unknown.\*` matches no webhooks type/
      ],
      "an unknown permission" => [
        "kind: flow\ndescription: x\nsteps:\n  - graphql: query { x }\n    permissions: [unknown:read]\n",
        /`permissions` takes a list of config\/permissions.yml permissions/
      ],
      "via: graphql on an action without a GraphQL one" => [
        "kind: flow\ndescription: x\nsteps:\n  - create_contract: { code: x }\n    via: graphql\n",
        /`create_contract` has no GraphQL action/
      ],
      "an unknown via" => [
        "kind: flow\ndescription: x\nsteps:\n  - get_contract: { external_id: x }\n    via: soap\n",
        /`via` must be one of rest, graphql/
      ],
      "a REST option on the GraphQL action" => [
        "kind: flow\ndescription: x\nsteps:\n  - get_contract_entitlements: { contractId: x }\n    via: graphql\n    api_key: k\n",
        /`get_contract_entitlements` does not take \["api_key"\]/
      ],
      "an action without a definition for the api_version asked" => [
        "kind: flow\ndescription: x\nsteps:\n  - create_contract: { code: x }\n    api_version: 1\n",
        /`create_contract` has no action for api_version 1/
      ],
      "an unknown via on the file" => [
        "kind: flow\ndescription: x\nvia: soap\nsteps: []\n", /`via` must be one of rest, graphql/
      ],
      "a test with an unknown organization key" => [
        "kind: flow\ntests: [{ description: a, organization: { colour: red }, steps: [] }]\n",
        /test 1: unknown `organization` keys \["colour"\]/
      ],
      "a test with an unknown api_version" => [
        "kind: flow\ntests: [{ description: a, api_version: 3, steps: [] }]\n", /test 1: `api_version` must be one of 1, 2/
      ],
      "perform_billing with an argument" => [
        "kind: flow\ndescription: x\nsteps:\n  - perform_billing: now\n", /step 1 \(perform_billing\): `perform_billing` takes no argument/
      ],
      "a pin that is not a bug id" => ["kind: flow\ndescription: x\npins: [the bug]\n", /`pins` must be a list of bug ids/],
      "a canary that pins a bug" => [
        "kind: flow\ndescription: x\npins: [BUG-1]\ncanary: { guards: x, fails_with: y }\n", /a canary cannot pin a bug/
      ]
    }.each do |case_name, (yaml, message)|
      context "with #{case_name}" do
        let(:yaml) { yaml }

        it "raises with the line" do
          expect { scenario }.to raise_error(Scenarist::InvalidScenario, message)
        end
      end
    end

    context "with pins numbered per area" do
      let(:yaml) { "kind: flow\ndescription: x\npins: [BUG-1, BUG-PLANS-2, BUG-CATALOG-PLANS-3]\n" }

      it "keeps the pins" do
        expect(scenario.key("pins")).to eq(%w[BUG-1 BUG-PLANS-2 BUG-CATALOG-PLANS-3])
      end
    end

    context "with the example file of the format" do
      let(:path) { Rails.root.join("spec/support/scenarios/example.yml").to_s }

      it "loads" do
        expect(config.load_all(path)).not_to be_empty
      end
    end
  end

  describe "actions.yml" do
    subject(:aliases) { catalog.load(scenario_file(yaml, comment: ""), taken: config.actions.names - catalog.entries.keys) }

    context "with the actions file" do
      let(:yaml) { File.read(Scenarios::ACTIONS_FILE) }

      it "loads every action" do
        expect(aliases.keys).to eq(catalog.entries.keys)
      end

      it "lists every name in its index comment, with its versions, in the order of the actions" do
        index = yaml.scan(/^#   (\w+) +(\S+(?: (?:v\d|graphql))*) /).map { |name, versions| [name, versions.split] }
        expect(index).to eq(aliases.map { |name, actions|
          [name, actions.map { it["graphql"] ? "graphql" : "v#{it["api_version"]}" }.sort_by { (it == "graphql") ? "z" : it }]
        })
      end
    end
  end

  describe "load with default params" do
    subject(:scenario) { config.load(path) }

    def bodies
      scenario.steps.drop(scenario.setup_size).map { it.options["body"] }
    end

    context "when the resource of a default param is bound" do
      let(:path) do
        scenario_file(<<~YAML)
          kind: flow
          description: ingests
          setup:
            customer:
            plan:
            subscription:
          steps:
            - ingest_event: { code: calls }
            - ingest_event: { code: calls, external_subscription_id: other }
        YAML
      end

      it "adds the default params the step leaves out, and keeps the ones it gives" do
        expect(bodies).to eq([
          {"event" => {"code" => "calls", "external_subscription_id" => "$subscription.external_id"}},
          {"event" => {"code" => "calls", "external_subscription_id" => "other"}}
        ])
      end
    end
  end

  describe "load with at and because" do
    subject(:scenario) { config.load(path) }

    let(:path) do
      scenario_file(<<~YAML)
        kind: flow
        description: bills
        at: "2026-03-01T00:00:00Z"
        setup:
          acme: { type: customer }
        steps:
          - perform_billing:
            at: "@now+31d"
          - get: invoices
            because: |
              100 units at 1.00 = 10_000 cents.
            expect: [{ fees_amount_cents: 10000 }]
      YAML
    end

    it "moves the clock before the setup, and keeps the time of a step and the reason of its expect in its options" do
      expect(scenario.setup_size).to eq(2)
      expect(scenario.steps.map { [it.action, it.args, it.options.except("body", "response_root")] }).to eq([
        ["travel", "2026-03-01T00:00:00Z", {}],
        ["post", "/api/v1/customers", {}],
        ["perform_billing", nil, {"at" => "@now+31d"}],
        ["get", "invoices", {"because" => "100 units at 1.00 = 10_000 cents.\n", "expect" => [{"fees_amount_cents" => 10000}]}]
      ])
      expect(scenario.steps.second.options["body"]).to eq("customer" => {"external_id" => "acme", "name" => "acme", "currency" => "USD"})
    end
  end

  describe "load_all" do
    subject(:scenarios) { config.load_all(path) }

    context "with an organization on a test" do
      let(:path) do
        scenario_file(<<~YAML)
          kind: flow
          organization:
            premium: true
            feature_flags: [product_catalog]
          tests:
            - description: keeps the organization of the file
              steps: []
            - description: replaces the feature flags
              organization: { feature_flags: [] }
              steps: []
        YAML
      end

      it "replaces the keys of the file organization that the test names" do
        expect(scenarios.map { it.key("organization") }).to eq([
          {"premium" => true, "feature_flags" => ["product_catalog"]},
          {"premium" => true, "feature_flags" => []}
        ])
      end
    end

    context "with an api_version and a via on each test" do
      let(:path) do
        scenario_file(<<~YAML)
          kind: flow
          setup:
            customer:
          tests:
            - description: reads through v1
              steps:
                - get_feature: { code: seats }
            - description: reads through v2
              api_version: 2
              steps:
                - get_feature: { code: seats }
            - description: reads through GraphQL
              via: graphql
              steps:
                - get_feature: { code: seats }
                - repeat: 1
                  step: { get_feature: { code: seats } }
                - get_feature: { code: seats }
                  via: rest
                - perform_billing
        YAML
      end

      it "runs the action steps of each test through its interface" do
        query = catalog.entries["get_feature"].find { it.key?("graphql") }["graphql"]
        steps = scenarios.map { it.steps.drop(it.setup_size).map { |step| [step.action, step.args] } }

        expect(scenarios.map { it.key("api_version") }).to eq([1, 2, 1])
        expect(steps).to eq([
          [["get", "/api/v1/features/seats"]],
          [["get", "/api/v2/features/seats"]],
          [["graphql", query], ["graphql", query], ["get", "/api/v1/features/seats"], ["perform_billing", nil]]
        ])
      end
    end
  end

  describe "the webhook endpoint of the organization", :scenario, type: :request do
    def endpoints(yaml)
      runner = Scenarist::Runner.new(config.load(scenario_file("kind: flow\ndescription: lists features\n#{yaml}")), host: self)
      runner.run
      runner.context.bindings["organization"].webhook_endpoints.count
    end

    it "is left out when no step reads `webhooks`" do
      expect(endpoints("steps: [{ get: features }]\n")).to eq(0)
    end

    it "is created when a step reads `webhooks`" do
      expect(endpoints("steps: [{ get: features }, { webhooks: { types: [feature.*] } }]\n")).to eq(1)
    end

    it "is created when `webhook_endpoint` asks for it" do
      expect(endpoints("organization: { webhook_endpoint: true }\nsteps: [{ get: features }]\n")).to eq(1)
    end
  end

  describe "the cache of loaded files" do
    let(:path) { Rails.root.join("spec/scenarios/invoices/draft_refresh_after_charge_update.yml").to_s }
    let(:cache_dir) { Dir.mktmpdir }

    # The cache of the Lago configuration, in a folder of its own.
    before { allow(config).to receive(:cache).and_return(Scenarist::Cache.new(**Scenarios::CACHE, dir: cache_dir)) }
    after { FileUtils.rm_rf(cache_dir) }

    it "reads a scenario file back as it was loaded" do
      loaded = config.loader.parse_all(path)

      expect(config.load_all(path)).to eq(loaded)
      expect(Dir.children(cache_dir).size).to eq(1)
      allow(config.loader).to receive(:parse_all)
      expect(config.load_all(path)).to eq(loaded)
      expect(config.loader).not_to have_received(:parse_all)
    end

    it "keeps nothing for a file outside spec/scenarios" do
      expect(config.load_all(scenario_file("kind: flow\ndescription: lists features\nsteps: [{ get: features }]\n")).size).to eq(1)
      expect(Dir.children(cache_dir)).to be_empty
    end
  end

  describe "the examples of a file" do
    # Records the examples the group would define.
    let(:examples) { [] }
    let(:group) do
      recorded = examples
      Class.new do
        define_singleton_method(:it) { |description, *tags, **metadata| recorded << [description, tags, metadata] }
      end
    end

    let(:path) { scenario_file("kind: flow\ndescription: finds a bug\ntags: [slow]\npins: [BUG-PLANS-1]\n") }

    it "defines one pending example for a pinned scenario, located in the file" do
      Scenarist::Adapters::RSpec.define_examples(group, config, path)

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
end
