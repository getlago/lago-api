# frozen_string_literal: true

require "rails_helper"

RSpec.describe Lago::StructureLoad do
  describe ".flags" do
    it "adds --single-transaction to the PostgreSQL load when LAGO_STRUCTURE_LOAD_SINGLE_TRANSACTION is true" do
      expect(described_class.flags(env: {"LAGO_STRUCTURE_LOAD_SINGLE_TRANSACTION" => "true"}))
        .to eq({postgresql: ["--single-transaction"]})
    end

    it "adds no flag when the variable is unset, empty or false" do
      envs = [{}, {"LAGO_STRUCTURE_LOAD_SINGLE_TRANSACTION" => ""}, {"LAGO_STRUCTURE_LOAD_SINGLE_TRANSACTION" => "false"}]

      expect(envs.map { described_class.flags(env: it) }).to all(eq({}))
    end

    it "reads the process environment by default" do
      stub_const("ENV", ENV.to_h.merge("LAGO_STRUCTURE_LOAD_SINGLE_TRANSACTION" => "true"))

      expect(described_class.flags).to eq({postgresql: ["--single-transaction"]})
    end
  end

  describe "with ActiveRecord::Tasks::DatabaseTasks" do
    let(:db_config) { ActiveRecord::Base.configurations.configs_for(env_name: "test", name: "primary") }

    around do |example|
      original = ActiveRecord::Tasks::DatabaseTasks.structure_load_flags
      ActiveRecord::Tasks::DatabaseTasks.structure_load_flags = described_class.flags(env:)
      example.run
    ensure
      ActiveRecord::Tasks::DatabaseTasks.structure_load_flags = original
    end

    def psql_args
      args = nil
      allow(Kernel).to receive(:system) { |_env, *command| args = command }
      ActiveRecord::Tasks::DatabaseTasks.structure_load(db_config, "db/structure.sql")
      args
    end

    context "when the variable is true" do
      let(:env) { {"LAGO_STRUCTURE_LOAD_SINGLE_TRANSACTION" => "true"} }

      it "passes --single-transaction to psql" do
        expect(psql_args).to include("--single-transaction")
      end

      it "adds no flag to the ClickHouse load" do
        expect(ActiveRecord::Tasks::DatabaseTasks.send(:structure_load_flags_for, "clickhouse")).to be_nil
      end
    end

    context "when the variable is unset" do
      let(:env) { {} }

      it "does not pass --single-transaction to psql" do
        expect(psql_args).not_to include("--single-transaction")
      end
    end
  end
end
