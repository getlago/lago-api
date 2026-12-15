# frozen_string_literal: true

require "rails_helper"
require "rake"

describe "organizations:retry_deletion" do # rubocop:disable RSpec/DescribeClass
  subject(:retry_deletion) { task.invoke }

  let(:task) { Rake::Task["organizations:retry_deletion"] }
  let(:organization) { create(:organization, deletion_requested_at: 91.days.ago) }
  let(:deletion_request) do
    create(:organization_deletion_request, organization_id: organization.id, status:, purge_at: 1.day.ago,
      failed_at: Time.zone.parse("2026-12-14T10:00:00Z"), last_error: {"class" => "ActiveRecord::LockWaitTimeout"})
  end
  let(:status) { :failed }
  let(:env) { {"ORGANIZATION_ID" => organization.id} }

  before do
    Rake.application.rake_require("tasks/organizations")
    Rake::Task.define_task(:environment)
    task.reenable
    stub_const("ENV", ENV.to_h.except("DRY_RUN").merge(env))
    deletion_request
  end

  it "prints what it would retry and changes nothing" do
    expect { retry_deletion }.to output(
      "Would set deletion request #{deletion_request.id} back to pending, failed at 2026-12-14T10:00:00Z " \
      "with {\"class\":\"ActiveRecord::LockWaitTimeout\"}.\nRun again with DRY_RUN=false to retry it.\n"
    ).to_stdout

    expect(deletion_request.reload).to be_failed
  end

  context "with DRY_RUN=false" do
    let(:env) { super().merge("DRY_RUN" => "false") }

    it "sets the request back to pending without an audit log" do
      expect { retry_deletion }.to output(
        "Deletion request #{deletion_request.id} is pending again: its purge starts within the hour.\n"
      ).to_stdout

      expect(deletion_request.reload).to have_attributes(status: "pending", failed_at: nil)
      expect(CsAdminAuditLog.count).to eq(0)
    end
  end

  context "without a deletion request" do
    let(:env) { {"ORGANIZATION_ID" => create(:organization).id} }

    it "aborts" do
      expect { retry_deletion }.to raise_error(SystemExit)
        .and output("No deletion request for organization #{env["ORGANIZATION_ID"].inspect}\n").to_stderr
    end
  end

  context "when the request did not fail" do
    let(:status) { :purging }

    it "aborts and changes nothing" do
      expect { retry_deletion }.to raise_error(SystemExit).and output(
        "Deletion request #{deletion_request.id} is purging: only a failed request can be retried\n"
      ).to_stderr
      expect(deletion_request.reload).to be_purging
    end
  end

  context "when the service refuses the retry" do
    let(:env) { super().merge("DRY_RUN" => "false") }

    before do
      allow(Admin::RetryOrganizationDeletionService).to receive(:call).and_wrap_original do |original, **args|
        OrganizationDeletionRequest.find(args[:deletion_request].id).update!(status: :purging)
        original.call(**args)
      end
    end

    it "aborts with the error" do
      expect { retry_deletion }.to raise_error(SystemExit).and output(/\ARetry refused: /).to_stderr
    end
  end
end
