# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::RetryService do
  subject(:retry_service) { described_class.new(webhook:) }

  let(:webhook) { create(:webhook, :failed) }

  before_all do
    create_default(:organization)
    create_default(:customer)
  end

  it "enqueues a SendWebhookJob" do
    expect { retry_service.call }.to have_enqueued_job(SendHttpWebhookJob).with(webhook)
  end

  context "with an alert webhook" do
    let(:webhook) { create(:webhook, :failed, webhook_type: "alert.triggered") }

    before { ENV["SIDEKIQ_WEBHOOK"] = "true" }
    after { ENV.delete("SIDEKIQ_WEBHOOK") }

    it "enqueues the job on the high priority queue" do
      expect { retry_service.call }
        .to have_enqueued_job(SendHttpWebhookJob).with(webhook).on_queue("webhook_worker_high_priority")
    end
  end

  it "assigns webhook to result" do
    result = retry_service.call

    expect(result.webhook.id).to eq(webhook.id)
  end

  context "when webhook is not found" do
    let(:webhook) { nil }

    it "returns an error" do
      result = retry_service.call

      expect(result).not_to be_success
      expect(result.error.error_code).to eq("webhook_not_found")
    end
  end

  context "when webhook is succeeded" do
    let(:webhook) { create(:webhook, :succeeded) }

    it "returns an error" do
      result = retry_service.call

      expect(result).not_to be_success
      expect(result.error.code).to eq("is_succeeded")
    end
  end

  context "when the organization is deactivated" do
    include_context "with self-serve enabled"

    let(:organization) { create(:organization, :deactivated) }
    let(:webhook) { create(:webhook, :failed, webhook_endpoint: create(:webhook_endpoint, organization:), organization:) }

    it "refuses the retry" do
      result = nil

      expect { result = retry_service.call }.not_to have_enqueued_job(SendHttpWebhookJob)
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("organization_deactivated")
    end
  end
end
