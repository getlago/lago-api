# frozen_string_literal: true

require "rails_helper"
require "rake"

describe "organizations:request_deletion" do # rubocop:disable RSpec/DescribeClass
  subject(:request_deletion) { task.invoke }

  let(:task) { Rake::Task["organizations:request_deletion"] }
  let(:organization) { create(:organization, name: "ACME Corp") }
  let(:env) { {"ORGANIZATION_ID" => organization.id, "REASON" => "The customer asked for the deletion of their data"} }

  before do
    Rake.application.rake_require("tasks/organizations")
    Rake::Task.define_task(:environment)
    task.reenable
    stub_const("ENV", ENV.to_h.except("DRY_RUN").merge(env))
    freeze_time
  end

  it "prints what it would request and requests nothing" do
    expect { request_deletion }.to output(
      "Would request the deletion of organization #{organization.id} (ACME Corp): closed now, billing terminated, " \
      "purged after #{90.days.from_now.iso8601}.\nRun again with DRY_RUN=false to request it.\n"
    ).to_stdout

    expect(OrganizationDeletionRequest.count).to eq(0)
    expect(organization.reload).not_to be_pending_deletion
  end

  context "with a sandbox" do
    let(:sandbox) { create(:organization, :sandbox, production_organization: organization, name: "ACME Sandbox") }

    before { sandbox }

    it "names the sandbox too" do
      expect { request_deletion }
        .to output(/organization #{organization.id} \(ACME Corp\) and its sandbox #{sandbox.id} \(ACME Sandbox\)/).to_stdout
    end
  end

  context "with DRY_RUN=false" do
    let(:env) { super().merge("DRY_RUN" => "false") }

    it "requests the deletion as CS Admin does, without a requester" do
      expect { request_deletion }.to output(/Requested deletion .* purged after #{90.days.from_now.iso8601}\./).to_stdout
        .and have_enqueued_job_after_commit(Organizations::TerminateBillingJob).with(organization)

      expect(OrganizationDeletionRequest.sole).to have_attributes(
        organization_id: organization.id,
        status: "pending",
        purge_at: 90.days.from_now,
        requested_by_user_id: nil,
        reason: "The customer asked for the deletion of their data"
      )
      expect(organization.reload).to be_pending_deletion
      expect(CsAdminAuditLog.count).to eq(0)
    end
  end

  context "without a reason" do
    let(:env) { super().merge("REASON" => " ", "DRY_RUN" => "false") }

    it "aborts" do
      expect { request_deletion }.to raise_error(SystemExit).and output("REASON is required\n").to_stderr
      expect(OrganizationDeletionRequest.count).to eq(0)
    end
  end

  context "with an unknown organization" do
    let(:env) { super().merge("ORGANIZATION_ID" => "unknown") }

    it "aborts" do
      expect { request_deletion }.to raise_error(SystemExit).and output("Organization \"unknown\" not found\n").to_stderr
    end
  end

  context "with a sandbox organization" do
    let(:env) { super().merge("ORGANIZATION_ID" => sandbox.id) }
    let(:sandbox) { create(:organization, :sandbox, production_organization: organization) }

    it "aborts" do
      expect { request_deletion }.to raise_error(SystemExit)
        .and output("Organization #{sandbox.id} is a sandbox: request the deletion of its production\n").to_stderr
    end
  end

  context "when a deletion was already requested" do
    let(:deletion_request) { create(:organization_deletion_request, organization_id: organization.id) }

    before { deletion_request }

    it "aborts" do
      expect { request_deletion }.to raise_error(SystemExit).and output(
        "Organization #{organization.id} already has a pending deletion request #{deletion_request.id}\n"
      ).to_stderr
    end
  end

  context "when the service refuses the request" do
    let(:env) { super().merge("DRY_RUN" => "false") }

    before do
      allow(Admin::RequestOrganizationDeletionService).to receive(:call).and_wrap_original do |original, **args|
        original.call(**args, organization_name: "renamed meanwhile")
      end
    end

    it "aborts with the error" do
      expect { request_deletion }.to raise_error(SystemExit).and output(/\ADeletion request refused: /).to_stderr
      expect(OrganizationDeletionRequest.count).to eq(0)
    end
  end
end
