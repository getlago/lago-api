# frozen_string_literal: true

require "rails_helper"

require "rake"

RSpec.describe "fonoa:import_tax_codes" do # rubocop:disable RSpec/DescribeClass
  let(:task) { Rake::Task["fonoa:import_tax_codes"] }
  let(:integration) { create(:fonoa_integration) }
  let(:integration_id) { integration.id }
  let(:csv) { "code,label\nfs_0504020000,Food\nfs_0504060000,Drinks\n" }
  let(:file) do
    Tempfile.new(["codes", ".csv"]).tap do |f|
      f.write(csv)
      f.flush
    end
  end
  let(:path) { file.path }
  let(:dry_run) { nil }

  around do |example|
    ENV["INTEGRATION_ID"] = integration_id
    ENV["FILE"] = path
    ENV["DRY_RUN"] = dry_run
    example.run
  ensure
    ENV["INTEGRATION_ID"] = nil
    ENV["FILE"] = nil
    ENV["DRY_RUN"] = nil
    file.close!
  end

  before do
    Rake.application.rake_require("tasks/fonoa")
    Rake::Task.define_task(:environment)
    task.reenable
  end

  def tax_codes
    IntegrationItem.where(integration:, item_type: :tax).pluck(:external_id)
  end

  context "with a dry run" do
    it "prints the additions and creates nothing" do
      expect { task.invoke }.to output(/DRY RUN.*\+ fs_0504020000\n\+ fs_0504060000\n2 added, 0 removed/m).to_stdout
      expect(IntegrationItem.count).to eq(0)
    end
  end

  context "when DRY_RUN is false" do
    let(:dry_run) { "false" }

    it "creates the tax items" do
      expect { task.invoke }.to output(/LIVE/).to_stdout
      expect(tax_codes).to match_array(%w[fs_0504020000 fs_0504060000])
    end

    context "when a second file drops a code" do
      let(:second) do
        Tempfile.new(["codes2", ".csv"]).tap do |f|
          f.write("code,label\nfs_0504020000,Food\n")
          f.flush
        end
      end

      after { second.close! }

      it "removes the missing code" do
        expect { task.invoke }.to output.to_stdout
        task.reenable
        ENV["FILE"] = second.path

        expect { task.invoke }.to output(/- fs_0504060000\n0 added, 1 removed/).to_stdout
        expect(tax_codes).to eq(%w[fs_0504020000])
      end
    end
  end

  context "when the file starts with a byte order mark" do
    let(:csv) { "\uFEFFcode,label\nfs_0504020000,Food\n" }
    let(:dry_run) { "false" }

    it "reads the code header" do
      expect { task.invoke }.to output(/1 added, 0 removed/).to_stdout
      expect(tax_codes).to eq(%w[fs_0504020000])
    end
  end

  context "when a header is missing" do
    let(:csv) { "code;label\nfs_0504020000;Food\n" }
    let(:dry_run) { "false" }

    before { create(:integration_item, integration:, item_type: :tax, external_id: "old_code", external_name: "Old") }

    it "aborts and changes nothing" do
      expect { task.invoke }.to raise_error(SystemExit).and output(/headers code,label/).to_stderr
      expect(IntegrationItem.pluck(:external_id, :external_name)).to eq([["old_code", "Old"]])
    end
  end

  context "without INTEGRATION_ID" do
    let(:integration_id) { nil }

    it "aborts with a usage message" do
      expect { task.invoke }.to raise_error(SystemExit).and output(/Usage/).to_stderr
    end
  end

  context "without FILE" do
    let(:path) { nil }

    it "aborts with a usage message" do
      expect { task.invoke }.to raise_error(SystemExit).and output(/Usage/).to_stderr
    end
  end

  context "when the file does not exist" do
    let(:path) { "/nonexistent/codes.csv" }
    let(:dry_run) { "false" }

    before { create(:integration_item, integration:, item_type: :tax, external_id: "old_code", external_name: "Old") }

    it "aborts and changes nothing" do
      expect { task.invoke }.to raise_error(SystemExit).and output(/File not found/).to_stderr
      expect(IntegrationItem.pluck(:external_id, :external_name)).to eq([["old_code", "Old"]])
    end
  end

  context "when the integration does not exist" do
    let(:integration_id) { SecureRandom.uuid }
    let(:dry_run) { "false" }

    before { create(:integration_item, integration:, item_type: :tax, external_id: "old_code", external_name: "Old") }

    it "aborts" do
      expect { task.invoke }.to raise_error(SystemExit).and output(/integration not found/).to_stderr
      expect(IntegrationItem.pluck(:external_id, :external_name)).to eq([["old_code", "Old"]])
    end
  end

  context "when the integration is not a Fonoa one" do
    let(:integration) { create(:anrok_integration) }
    let(:dry_run) { "false" }

    before { create(:integration_item, integration:, item_type: :tax, external_id: "old_code", external_name: "Old") }

    it "aborts and changes nothing" do
      expect { task.invoke }.to raise_error(SystemExit).and output(/value_is_invalid/).to_stderr
      expect(IntegrationItem.pluck(:external_id, :external_name)).to eq([["old_code", "Old"]])
    end
  end

  context "when a row has no code" do
    let(:csv) { "code,label\nfs_1,Food\n,Drinks\n" }
    let(:dry_run) { "false" }

    before { create(:integration_item, integration:, item_type: :tax, external_id: "old_code", external_name: "Old") }

    it "aborts and changes nothing" do
      expect { task.invoke }.to raise_error(SystemExit).and output(/value_is_mandatory/).to_stderr
      expect(IntegrationItem.pluck(:external_id, :external_name)).to eq([["old_code", "Old"]])
    end
  end

  context "when a code is duplicated" do
    let(:csv) { "code,label\nfs_1,Food\nfs_1,Drinks\n" }
    let(:dry_run) { "false" }

    before { create(:integration_item, integration:, item_type: :tax, external_id: "old_code", external_name: "Old") }

    it "aborts and changes nothing" do
      expect { task.invoke }.to raise_error(SystemExit).and output(/value_already_exist/).to_stderr
      expect(IntegrationItem.pluck(:external_id, :external_name)).to eq([["old_code", "Old"]])
    end
  end
end
