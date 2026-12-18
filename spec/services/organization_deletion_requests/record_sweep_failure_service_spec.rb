# frozen_string_literal: true

require "rails_helper"

RSpec.describe OrganizationDeletionRequests::RecordSweepFailureService do
  subject(:result) { described_class.call(deletion_request:, organization_id:, error:) }

  let(:deletion_request) { create(:organization_deletion_request, status:, last_error: {"class" => "ActiveRecord::LockWaitTimeout"}) }
  let(:status) { :purged }
  let(:organization_id) { SecureRandom.uuid }
  let(:error) { Organizations::PurgeClickhouseService::Error.new("ClickHouse error 497") }

  it "records the error on the request, and tells CS" do
    expect(result).to be_success
    expect(deletion_request.reload.last_error).to eq("class" => "Organizations::PurgeClickhouseService::Error", "message" => "ClickHouse error 497")
    expect(OrganizationDeletionRequests::NotifyJob).to have_been_enqueued
      .with(deletion_request.id, "clickhouse_sweep_failed", organization_id, nil)
  end

  context "with an error whose message Lago does not build" do
    let(:error) { ActiveRecord::StatementInvalid.new("PG::Error: values of a row") }

    it "records its class only" do
      result
      expect(deletion_request.reload.last_error).to eq("class" => "ActiveRecord::StatementInvalid")
    end
  end

  %i[purging failed].each do |other_status|
    context "when the request is #{other_status}" do
      let(:status) { other_status }

      it "keeps the request's error, and names the class in the alert" do
        result
        expect(deletion_request.reload.last_error).to eq("class" => "ActiveRecord::LockWaitTimeout")
        expect(OrganizationDeletionRequests::NotifyJob).to have_been_enqueued
          .with(deletion_request.id, "clickhouse_sweep_failed", organization_id, "Organizations::PurgeClickhouseService::Error")
      end
    end
  end
end
