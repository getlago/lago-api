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
        expect(scenario).to have_attributes(
          description: "creates a plan",
          organization: {"feature_flags" => ["product_catalog"]},
          api_version: 1,
          setup_size: 2,
          webhooks: false,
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
        expect(scenario.steps.drop(1).map { it.except("line") }).to eq([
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
          {"action" => "graphql", "args" => Scenarios::Aliases.all["update_contract_entitlement"].first["graphql"],
           "name" => "update_contract_entitlement", "label" => "step 4 (update_contract_entitlement)",
           "options" => {"permissions" => ["contracts:update"],
                         "variables" => {"contractId" => "$create_contract.lago_id", "entitlement" => {"featureCode" => "seats"}}}}
        ])
      end
    end

    context "with a repeated step" do
      let(:yaml) do
        <<~YAML
          kind: flow
          description: repeats a step
          api_version: 2
          steps:
            - repeat: 2
              step:
                create_feature: { code: seats_$index, name: Seats $index }
                as: seats_$index
                expect: { code: seats_$index, position: $index }
            - get_feature: { code: $seats_1.code }
            - repeat: 2
              as: features
              step: { get_feature: { code: seats_$index } }
            - get_feature: { code: $features.1.code }
        YAML
      end

      it "expands it once per index from 0, with `$index` replaced, and collects the runs under its `as`" do
        expect(scenario.steps.map { it.slice("args", "name", "label", "collect") }).to eq([
          {"args" => "/api/v2/features", "name" => "seats_0", "label" => "step 1.0 (create_feature)"},
          {"args" => "/api/v2/features", "name" => "seats_1", "label" => "step 1.1 (create_feature)"},
          {"args" => "/api/v2/features/$seats_1.code", "name" => "get_feature", "label" => "step 2 (get_feature)"},
          {"args" => "/api/v2/features/seats_0", "name" => "get_feature", "label" => "step 3.0 (get_feature)",
           "collect" => ["features", 0]},
          {"args" => "/api/v2/features/seats_1", "name" => "get_feature", "label" => "step 3.1 (get_feature)",
           "collect" => ["features", 1]},
          {"args" => "/api/v2/features/$features.1.code", "name" => "get_feature", "label" => "step 4 (get_feature)"}
        ])
        expect(scenario.steps.second["options"]).to include(
          "body" => {"feature" => {"code" => "seats_1", "name" => "Seats 1"}},
          "expect" => {"code" => "seats_1", "position" => 1}
        )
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
        expect(scenario.steps.map { it.values_at("action", "args") }).to eq([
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
        query = Scenarios::Aliases.all["get_contract_entitlements"].find { it.key?("graphql") }["graphql"]
        expect(scenario.steps.map { it.values_at("action", "args", "options") }).to eq([
          ["get", "/api/v2/contracts/ctr/entitlements", {"response_root" => "contract_entitlements"}],
          ["graphql", query, {"variables" => {"contractId" => "abc"}, "permissions" => ["contracts:view"]}],
          ["get", "/api/v2/contracts/ctr/entitlements", {"response_root" => "contract_entitlements"}]
        ])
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
      "an invalid time" => ["kind: flow\ndescription: x\nsteps:\n  - travel: \"@later\"\n", /invalid time `@later`/],
      "a webhook pattern that matches no type" => [
        "kind: flow\ndescription: x\nsteps:\n  - webhooks: { types: [unknown.*] }\n", /`unknown.\*` matches no webhooks type/
      ],
      "an unknown permission" => [
        "kind: flow\ndescription: x\nsteps:\n  - graphql: query { x }\n    permissions: [unknown:read]\n",
        /`permissions` takes a list of config\/permissions.yml permissions/
      ],
      "an unknown format" => [
        "kind: flow\ndescription: x\nsetup:\n  id: { type: value, value: x }\nsteps:\n  - expect:\n      $id: { ~format: other }\n",
        /unknown format `other`/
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
      "an action without the argument of its path" => [
        "kind: flow\ndescription: x\nsteps:\n  - update_contract: { name: x }\n",
        /step 1 \(update_contract\): `update_contract` needs `external_id` for its path/
      ],
      "an action with an option it does not take" => [
        "kind: flow\ndescription: x\nsteps:\n  - create_contract: { code: x }\n    body: { contract: {} }\n",
        /`create_contract` does not take \["body"\]/
      ],
      "an unknown matcher" => [
        "kind: flow\ndescription: x\nsetup:\n  id: { type: value, value: x }\nsteps:\n  - expect:\n      $id: { ~exat: x }\n",
        /`~exat` must be one of ~unordered, ~exact, ~not, ~format, ~time, ~decimal, ~json, ~length, ~match, alone in its hash/
      ],
      "~match without ~length" => [
        "kind: flow\ndescription: x\nsetup:\n  id: { type: value, value: [x] }\nsteps:\n  - expect:\n      $id: { ~match: [x] }\n",
        /`~match` must be one of .*, alone in its hash \(`~match` goes with `~length`\)/
      ],
      "a ~length that is not a count" => [
        "kind: flow\ndescription: x\nsetup:\n  id: { type: value, value: [x] }\nsteps:\n  - expect:\n      $id: { ~length: -1 }\n",
        /`~length` takes a number of items, 0 or more/
      ],
      "a matcher next to other keys" => [
        "kind: flow\ndescription: x\nsetup:\n  id: { type: value, value: x }\nsteps:\n  - expect:\n      $id: { ~not: x, code: y }\n",
        /`~not` must be one of .*, alone in its hash/
      ],
      "error with expect" => [
        "kind: flow\ndescription: x\nsteps:\n  - get: features\n    error: { status: 404 }\n    expect: {}\n",
        /step 1 \(get\): `error` and `expect` cannot go together/
      ],
      "error with as" => [
        "kind: flow\ndescription: x\nsteps:\n  - get_feature: { code: x }\n    error: { status: 404 }\n    as: f\n",
        /step 1 \(get_feature\): `error` and `as` cannot go together: a step that answers an error binds nothing/
      ],
      "error with raw" => [
        "kind: flow\ndescription: x\nsteps:\n  - get: features\n    error: { status: 404 }\n    raw: true\n",
        /step 1 \(get\): `error` and `raw` cannot go together/
      ],
      "a body on a get" => [
        "kind: flow\ndescription: x\nsteps:\n  - get: features\n    body: { code: x }\n",
        /step 1 \(get\): `get` and `body` cannot go together: a GET sends no body: use `params`/
      ],
      "error with as in a repeated step" => [
        "kind: flow\ndescription: x\nsteps:\n  - repeat: 2\n    step: { get: features, error: { status: 404 }, as: f_$index }\n",
        /step 1.0 \(get\): `error` and `as` cannot go together/
      ],
      "a repeat without a step" => [
        "kind: flow\ndescription: x\nsteps:\n  - repeat: 2\n", /step 1: `repeat` takes a number of times from 1, a `step`, and optionally `as`/
      ],
      "a repeat of zero times" => [
        "kind: flow\ndescription: x\nsteps:\n  - repeat: 0\n    step: { travel: \"@now+1d\" }\n",
        /step 1: `repeat` takes a number of times from 1, a `step`, and optionally `as`/
      ],
      "a repeat with another key" => [
        "kind: flow\ndescription: x\nsteps:\n  - repeat: 2\n    step: { travel: \"@now+1d\" }\n    expect: {}\n",
        /step 1: `repeat` takes a number of times from 1, a `step`, and optionally `as`/
      ],
      "a repeated step bound without $index" => [
        "kind: flow\ndescription: x\nsteps:\n  - repeat: 2\n    step: { get_features: {}, as: features }\n",
        /step 1: `as` of a repeated step needs `\$index`/
      ],
      "a repeat bound under a name with $index" => [
        "kind: flow\ndescription: x\nsteps:\n  - repeat: 2\n    as: f_$index\n    step: { get_features: {} }\n",
        /step 1: `as` of a repeat takes a name, without `\$index`/
      ],
      "a nested repeat" => [
        "kind: flow\ndescription: x\nsteps:\n  - repeat: 2\n    step: { repeat: 2, step: { travel: \"@now+1d\" } }\n",
        /step 1: a repeated step cannot repeat/
      ],
      "tests with steps" => [
        "kind: flow\nsteps: []\ntests: [{ description: a, steps: [] }]\n", /`steps` goes in each test of `tests`/
      ],
      "a test without description" => [
        "kind: flow\ntests: [{ steps: [] }]\n", /test 1: `description` is required/
      ],
      "a test without steps" => [
        "kind: flow\ntests: [{ description: a }]\n", /test 1: `steps` takes a list/
      ],
      "two tests with one description" => [
        "kind: flow\ntests: [{ description: a, steps: [] }, { description: a, steps: [] }]\n", /each test needs its own `description`: \["a"\]/
      ],
      "a test that rebinds a setup name" => [
        "kind: flow\nsetup: { customer: }\ntests: [{ description: a, setup: { customer: }, steps: [] }]\n",
        /test 1: the `setup` of the file already binds \["customer"\]/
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
      "at on a travel" => [
        "kind: flow\ndescription: x\nsteps:\n  - travel: \"@now+1d\"\n    at: \"@now\"\n", /step 1 \(travel\): `travel` takes no `at`/
      ],
      "at that is not a time" => [
        "kind: flow\ndescription: x\nsteps:\n  - get: features\n    at: 3\n", /step 1 \(get\): `at` takes a time/
      ],
      "at on a setup resource" => [
        "kind: flow\ndescription: x\nsetup:\n  acme: { type: customer, at: \"2026-03-01T00:00:00Z\" }\n",
        /`acme`: a `setup` resource takes no `at`: put `at` on the file or the test/
      ],
      "because without expect" => [
        "kind: flow\ndescription: x\nsteps:\n  - get: features\n    because: 1 + 1\n", /step 1 \(get\): `because` explains an `expect`: add one/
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

  describe "Aliases.load" do
    subject(:aliases) { Scenarios::Aliases.load(scenario_file(yaml, comment: "")) }

    context "with the actions file" do
      let(:yaml) { File.read(Scenarios::Aliases::FILE) }

      it "loads every action" do
        expect(aliases.keys).to eq(Scenarios::Aliases.all.keys)
      end

      it "lists every name in its index comment, with its versions, in the order of the actions" do
        index = yaml.scan(/^#   (\w+) +(\S+(?: (?:v\d|graphql))*) /).map { |name, versions| [name, versions.split] }
        expect(index).to eq(aliases.map { |name, actions|
          [name, actions.map { it["graphql"] ? "graphql" : "v#{it["api_version"]}" }.sort_by { (it == "graphql") ? "z" : it }]
        })
      end
    end

    context "with a GraphQL action that takes its arguments as one variable" do
      let(:yaml) { "- { name: x, graphql: \"mutation($input: X!) { x(input: $input) }\", variable: input }\n" }

      it "passes the arguments under that variable" do
        expect(Scenarios::Aliases.graphql_variables(aliases["x"].first, {"code" => "seats"})).to eq("input" => {"code" => "seats"})
      end
    end

    context "with a REST and a GraphQL action under one name" do
      let(:yaml) { "- { name: x, method: get, path: x }\n- { name: x, graphql: \"query { b }\" }\n" }

      it "keeps both" do
        expect(aliases["x"].map(&:keys)).to eq([%w[name method path], %w[name graphql]])
      end
    end

    context "with the keys that read the response" do
      let(:yaml) do
        <<~YAML
          - { name: rooted, method: post, path: x, root: feature }
          - { name: response_rooted, method: post, path: x, root: entitlement, response_root: plan_entitlement }
          - { name: whole, method: get, path: x, raw_response: true }
          - { name: plain, method: get, path: x }
        YAML
      end

      it "reads the response under response_root, else root, or whole with raw_response" do
        expect(aliases.transform_values { Scenarios::Aliases.response_options(it.first) }).to eq(
          "rooted" => {"response_root" => "feature"},
          "response_rooted" => {"response_root" => "plan_entitlement"},
          "whole" => {"raw" => true},
          "plain" => {}
        )
      end
    end

    {
      "a hash of actions" => ["x: { method: get, path: x }\n", /the file must hold a list of actions/],
      "an action without a name" => ["- { method: get, path: x }\n", /action 1 must be a hash with a `name`/],
      "a name that is already an action" => ["- { name: post, method: post, path: x }\n", /`post`: is already an action or an option/],
      "an unknown method" => ["- { name: x, method: fetch, path: x }\n", /`x`: `method` must be one of get, post/],
      "a REST action without a path" => ["- { name: x, method: get }\n", /`x`: `path` takes a path/],
      "an unknown key" => ["- { name: x, method: get, path: x, body: {} }\n", /`x`: a REST action takes .*, not \["body"\]/],
      "a GraphQL action with a REST key" => [
        "- { name: x, graphql: \"query { x }\", path: x }\n", /`x`: a GraphQL action takes name, graphql, variable, default_params, not \["path"\]/
      ],
      "default params that are not references" => [
        "- { name: x, method: get, path: x, default_params: { a: plain } }\n",
        /`x`: `default_params` takes a hash of arguments, each a reference such as `\$subscription.external_id`/
      ],
      "a response_root equal to root" => [
        "- { name: x, method: post, path: x, root: a, response_root: a }\n", /`x`: `response_root` is the same as `root`/
      ],
      "an empty response_root" => ["- { name: x, method: get, path: x, response_root: '' }\n", /`x`: `response_root` takes a key/],
      "a response_root with raw_response" => [
        "- { name: x, method: get, path: x, response_root: a, raw_response: true }\n",
        /`x`: `response_root` and `raw_response` cannot go together/
      ],
      "a raw_response that is not true" => ["- { name: x, method: get, path: x, raw_response: yes_please }\n", /`x`: `raw_response` takes true/],
      "a name defined twice for one api_version" => [
        "- { name: x, method: get, path: x, api_version: 1 }\n- { name: x, method: get, path: y, api_version: 1 }\n",
        /`x` has more than one REST action: each needs its own `api_version`/
      ],
      "two GraphQL actions under one name" => [
        "- { name: x, graphql: \"query { a }\" }\n- { name: x, graphql: \"query { b }\" }\n",
        /`x` has more than one GraphQL action/
      ],
      "a name defined twice, once without api_version" => [
        "- { name: x, method: get, path: x }\n- { name: x, method: get, path: y, api_version: 2 }\n",
        /`x` has more than one REST action/
      ]
    }.each do |invalid, (yaml, message)|
      context "with #{invalid}" do
        let(:yaml) { yaml }

        it "raises" do
          expect { aliases }.to raise_error(Scenarios::InvalidScenario, message)
        end
      end
    end
  end

  describe "Loader.load with default params" do
    subject(:scenario) { Scenarios::Loader.load(path) }

    def bodies
      scenario.steps.drop(scenario.setup_size).map { it["options"]["body"] }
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

    context "when the resource of a default param is not bound before the step" do
      let(:path) do
        scenario_file(<<~YAML)
          kind: flow
          description: ingests
          steps:
            - ingest_event: { code: calls }
            - value: { text: x }
              as: subscription
        YAML
      end

      it "leaves the default param out" do
        expect(bodies.first).to eq({"event" => {"code" => "calls"}})
      end
    end

    context "when a path takes a default param whose resource is not bound" do
      let(:path) { scenario_file("kind: flow\ndescription: x\nsteps:\n  - update_plan_charge: { code: amount }\n") }

      it "raises on the missing path argument" do
        expect { scenario }.to raise_error(Scenarios::InvalidScenario, /step 1 \(update_plan_charge\): `update_plan_charge` needs `plan_code` for its path/)
      end
    end
  end

  describe "Loader.load with at and because" do
    subject(:scenario) { Scenarios::Loader.load(path) }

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

    it "moves the clock before the setup, and keeps the time of a step and the reason of its expect next to its options" do
      expect(scenario.setup_size).to eq(2)
      expect(scenario.steps.map { it.values_at("action", "args", "at", "because", "options") }).to eq([
        ["travel", "2026-03-01T00:00:00Z", nil, nil, {}],
        ["customer", {"external_id" => "acme", "name" => "acme", "currency" => "USD"}, nil, nil, {}],
        ["perform_billing", nil, "@now+31d", nil, {}],
        ["get", "invoices", nil, "100 units at 1.00 = 10_000 cents.", {"expect" => [{"fees_amount_cents" => 10000}]}]
      ])
    end
  end

  describe "Loader.load_all" do
    subject(:scenarios) { Scenarios::Loader.load_all(path) }

    context "with a file under spec/scenarios" do
      let(:path) { Rails.root.join("spec/scenarios/invoices/draft_refresh_after_charge_update.yml").to_s }
      let(:cache_dir) { Dir.mktmpdir }

      before { stub_const("Scenarios::Loader::CACHE_DIR", cache_dir) }
      after { FileUtils.rm_rf(cache_dir) }

      it "caches the scenarios by content and reads them back unchanged" do
        parsed = Scenarios::Loader.parse_all(path, File.read(path))

        expect(scenarios).to eq(parsed)
        expect(Dir.children(cache_dir).size).to eq(1)
        allow(Scenarios::Loader).to receive(:parse_all)
        expect(Scenarios::Loader.load_all(path)).to eq(parsed)
        expect(Scenarios::Loader).not_to have_received(:parse_all)
      end
    end

    context "with a file outside spec/scenarios" do
      let(:path) { scenario_file("kind: flow\ndescription: lists invoices\nsteps: [{ get: invoices }]\n") }
      let(:cache_dir) { Dir.mktmpdir }

      before { stub_const("Scenarios::Loader::CACHE_DIR", cache_dir) }
      after { FileUtils.rm_rf(cache_dir) }

      it "does not cache it" do
        expect(scenarios.size).to eq(1)
        expect(Dir.children(cache_dir)).to be_empty
      end
    end

    context "with a webhooks step in one test" do
      let(:path) do
        scenario_file(<<~YAML)
          kind: flow
          tests:
            - description: reads webhooks
              steps: [{ webhooks: { types: [plan.*] } }]
            - description: does not
              steps: [{ get: invoices }]
        YAML
      end

      it "flags only the test that reads them" do
        expect(scenarios.map(&:webhooks)).to eq([true, false])
      end
    end

    context "with an at on the file and on a test" do
      let(:path) do
        scenario_file(<<~YAML)
          kind: flow
          at: "2026-03-01T00:00:00Z"
          setup:
            customer:
          tests:
            - description: starts with the file
              steps: [{ get: invoices }]
            - description: starts later
              at: "2026-06-01T00:00:00Z"
              steps: [{ get: invoices }]
        YAML
      end

      it "moves the clock before the setup, to the time of the test when it has one" do
        expect(scenarios.map { it.steps.first.values_at("action", "args") }).to eq([
          ["travel", "2026-03-01T00:00:00Z"], ["travel", "2026-06-01T00:00:00Z"]
        ])
      end
    end

    context "with tests" do
      let(:path) do
        scenario_file(<<~YAML)
          kind: flow
          tags: [entitlements]
          setup:
            customer:
          tests:
            - description: reads a feature
              tags: [slow]
              steps:
                - get_feature: { code: seats }
            - description: reads it again
              setup:
                plan:
              steps:
                - get_feature: { code: seats }
        YAML
      end

      it "gives one scenario per test, each with the setup of the file and of its test" do
        expect(scenarios.map { it.to_h.values_at(:description, :tags, :setup_size) }).to eq([
          ["reads a feature", %i[entitlements slow], 1],
          ["reads it again", %i[entitlements], 2]
        ])
        expect(scenarios.map { it.steps.map { |step| step["label"] } }).to eq([
          ["setup customer (customer)", "test 1 step 1 (get_feature)"],
          ["setup customer (customer)", "setup plan (plan)", "test 2 step 1 (get_feature)"]
        ])
      end
    end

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
        expect(scenarios.map(&:organization)).to eq([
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
        query = Scenarios::Aliases.all["get_feature"].find { it.key?("graphql") }["graphql"]
        steps = scenarios.map { it.steps.drop(it.setup_size).map { |step| step.values_at("action", "args") } }

        expect(scenarios.map(&:api_version)).to eq([1, 2, 1])
        expect(steps).to eq([
          [["get", "/api/v1/features/seats"]],
          [["get", "/api/v2/features/seats"]],
          [["graphql", query], ["graphql", query], ["get", "/api/v1/features/seats"], ["perform_billing", nil]]
        ])
      end
    end

    context "without tests" do
      let(:path) { scenario_file("kind: flow\ndescription: x\nsteps:\n  - perform_billing\n") }

      it "gives the one scenario of the file" do
        expect(scenarios.map { it.steps.map { |step| step["action"] } }).to eq([["perform_billing"]])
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
      "~length" => [[1, 2], {"~length" => 2}, [1], {"~length" => 1}],
      "~length with ~match" => [
        [{"a" => 1, "b" => 2}], {"~length" => 1, "~match" => [{"a" => 1}]},
        [{"a" => 2}], {"~length" => 1, "~match" => [{"a" => 2}]}
      ],
      "~length with a ~match that fails on length" => [
        [1, 2], {"~match" => {"~unordered" => [2, 1]}, "~length" => 2},
        [2, 1, 1], {"~length" => 3, "~match" => [2, 1, 1]}
      ],
      "a plain key named like a matcher" => [{"format" => "pdf"}, {"format" => "pdf"}, {"format" => "csv"}, {"format" => "csv"}]
    }.each do |matcher, (matching, expected, other, projected)|
      it "matches #{matcher}" do
        expect(project(matching, expected)).to eq(expected)
        expect(project(other, expected)).to eq(projected)
      end
    end

    describe "#read_response" do
      def read(body, root, raw: false)
        runner.send(:read_response, body, root, raw, "GET /api/v2/x")
      end

      it "gives the value under the root, or the body without its single key" do
        expect(read({"plan_entitlement" => {"code" => "seats"}}, "plan_entitlement")).to eq({"code" => "seats"})
        expect(read({"features" => [], "meta" => {}}, nil)).to eq([])
        expect(read({"features" => [], "meta" => {}}, nil, raw: true)).to eq({"features" => [], "meta" => {}})
      end

      it "fails when the response has no such root" do
        expect { read({"entitlement" => {}}, "plan_entitlement") }.to raise_error(
          RSpec::Expectations::ExpectationNotMetError, 'GET /api/v2/x answered without `plan_entitlement`: {"entitlement":{}}'
        )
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
