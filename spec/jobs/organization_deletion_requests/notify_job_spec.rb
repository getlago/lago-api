# frozen_string_literal: true

require "rails_helper"

RSpec.describe OrganizationDeletionRequests::NotifyJob do
  let(:deletion_request) { create(:organization_deletion_request) }
  let(:webhook_url) { "https://hooks.slack.com/services/test/webhook" }

  before { stub_const("ENV", ENV.to_h.merge("CS_ADMIN_SLACK_WEBHOOK_URL" => webhook_url)) }

  it "posts the transition" do
    stub_request(:post, webhook_url).to_return(status: 200, body: "ok")

    described_class.perform_now(deletion_request.id, "purging")

    expect(a_request(:post, webhook_url)).to have_been_made.once
  end

  it "passes the organization and the error class of a termination that gave up" do
    stub_request(:post, webhook_url).to_return(status: 200, body: "ok")

    described_class.perform_now(deletion_request.id, "termination_failed", deletion_request.organization_id, "RuntimeError")

    expect(a_request(:post, webhook_url).with { JSON.parse(it.body).dig("blocks", 0, "text", "text").include?(": RuntimeError. Some") })
      .to have_been_made.once
  end

  context "when Slack is unavailable" do
    before { stub_request(:post, webhook_url).to_return(status: 503) }

    it "retries the job" do
      expect { described_class.perform_now(deletion_request.id, "purging") }.to have_enqueued_job(described_class)
    end
  end
end
