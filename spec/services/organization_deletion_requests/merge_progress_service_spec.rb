# frozen_string_literal: true

require "rails_helper"

RSpec.describe OrganizationDeletionRequests::MergeProgressService do
  subject(:result) { described_class.call(deletion_request:, deleted_counts:, versions_cursors:, attributes:) }

  let(:deletion_request) do
    create(:organization_deletion_request, status: :purging, deleted_counts: {"customers" => 2}, versions_cursors: {"sandbox-id" => 10})
  end
  let(:deleted_counts) { {"customers" => 3, "fees" => 1} }
  let(:versions_cursors) { {"production-id" => 5} }
  let(:attributes) { {last_error: nil} }

  it "adds the counts, merges the cursors and sets the attributes" do
    deletion_request.update!(last_error: {"class" => "ActiveRecord::LockWaitTimeout"})

    expect(result).to be_success
    expect(deletion_request.reload).to have_attributes(
      deleted_counts: {"customers" => 5, "fees" => 1}, # 2 + 3 customers
      versions_cursors: {"sandbox-id" => 10, "production-id" => 5},
      last_error: nil
    )
  end

  context "when another writer added counts since the request was read" do
    before do
      deletion_request
      OrganizationDeletionRequest.find(deletion_request.id).update!(deleted_counts: {"customers" => 2, "clickhouse.api_logs" => 4})
    end

    it "keeps them" do
      result
      expect(deletion_request.reload.deleted_counts).to eq("customers" => 5, "clickhouse.api_logs" => 4, "fees" => 1)
    end
  end
end
