# frozen_string_literal: true

require "rails_helper"

RSpec.describe OrganizationDeletionRequests::NotifyService do
  subject(:result) { described_class.call(deletion_request:, event:) }

  let(:organization) { create(:organization, name: "ACME Corp") }
  let(:deletion_request) do
    create(:organization_deletion_request, organization_id: organization.id, attempts: 2, last_error:, deleted_counts: {"customers" => 3, "invoices" => 4})
  end
  let(:last_error) { nil }
  let(:event) { "purged" }
  let(:webhook_url) { "https://hooks.slack.com/services/test/webhook" }
  let(:subject_text) { "organization `#{organization.id}` (request `#{deletion_request.id}`)" }

  before do
    stub_const("ENV", ENV.to_h.merge("CS_ADMIN_SLACK_WEBHOOK_URL" => webhook_url))
    stub_request(:post, %r{hooks\.slack\.com}).to_return(status: 200, body: "ok")
  end

  def posted_text
    text = nil
    expect(a_request(:post, webhook_url).with { text = JSON.parse(it.body)["blocks"].first["text"]["text"] }).to have_been_made.once
    text
  end

  it "posts the purge with the rows deleted" do
    expect(result).to be_success
    expect(posted_text).to eq("[✅ Purged] #{subject_text}: 7 rows deleted.") # 3 customers + 4 invoices
  end

  context "when the purge starts" do
    let(:event) { "purging" }

    it "asks to stop the Data Pipeline sync, without the organization's name" do
      result
      expect(posted_text).to eq("[🧹 Purge started] #{subject_text}, attempt 2. Stop its Data Pipeline sync if it has one.")
    end
  end

  context "when the purge is held" do
    let(:event) { "held" }
    let(:last_error) { {"reason" => "invoice_generating"} }

    it "names the reason, without the organization's name" do
      result
      expect(posted_text).to eq("[⏸️ Purge held] #{subject_text}: invoice_generating. It starts once this is settled, checked every hour.")
    end
  end

  context "when the purge failed" do
    let(:event) { "failed" }
    let(:last_error) { {"class" => "ActiveRecord::QueryCanceled", "sqlstate" => "57014", "table" => "fees", "temporary_failures" => 5} }

    it "names the error, without the organization's name" do
      result
      expect(posted_text).to eq("[❌ Purge failed] #{subject_text}, attempt 2: ActiveRecord::QueryCanceled, 57014, fees.")
    end

    context "when the organization row is already gone" do
      let(:deletion_request) do
        create(:organization_deletion_request, organization_id: SecureRandom.uuid, attempts: 2, last_error:)
      end

      it "gives its id" do
        expect(result).to be_success
        expect(posted_text).to eq(
          "[❌ Purge failed] organization `#{deletion_request.organization_id}` (request `#{deletion_request.id}`), " \
          "attempt 2: ActiveRecord::QueryCanceled, 57014, fees."
        )
      end
    end
  end

  context "when the billing termination of the sandbox gave up" do
    subject(:result) do
      described_class.call(deletion_request:, event:, organization_id: sandbox.id, error_class: "LagoHttpClient::HttpError")
    end

    let(:event) { "termination_failed" }
    let(:sandbox) { create(:organization, :sandbox, name: "ACME Corp sandbox", production_organization: organization) }

    it "gives the sandbox id and the error class, without its name" do
      result
      expect(posted_text).to eq(
        "[❌ Billing termination failed] organization `#{sandbox.id}` (request `#{deletion_request.id}`): " \
        "LagoHttpClient::HttpError. Some subscriptions, contracts or wallets may still be live."
      )
    end
  end

  context "with a ClickHouse sweep that gave up" do
    subject(:result) { described_class.call(deletion_request:, event:, organization_id:) }

    let(:event) { "clickhouse_sweep_failed" }
    let(:organization_id) { SecureRandom.uuid }
    let(:last_error) { {"class" => "Organizations::PurgeClickhouseService::Error", "message" => "ClickHouse error 497"} }

    it "names the ids and the error only" do
      result
      expect(posted_text).to eq(
        "[❌ ClickHouse sweep failed] organization `#{organization_id}` (request `#{deletion_request.id}`): " \
        "Organizations::PurgeClickhouseService::Error, ClickHouse error 497. Rows of the organization may remain in " \
        "ClickHouse: enqueue `Organizations::PurgeClickhouseJob` again once this is fixed."
      )
    end

    context "when the request kept its own error" do
      subject(:result) { described_class.call(deletion_request:, event:, organization_id:, error_class: "ActiveRecord::StatementInvalid") }

      let(:last_error) { {"class" => "ActiveRecord::LockWaitTimeout", "temporary_failures" => 1} }

      it "names the error class of the sweep" do
        result
        expect(posted_text).to eq(
          "[❌ ClickHouse sweep failed] organization `#{organization_id}` (request `#{deletion_request.id}`): " \
          "ActiveRecord::StatementInvalid. Rows of the organization may remain in " \
          "ClickHouse: enqueue `Organizations::PurgeClickhouseJob` again once this is fixed."
        )
      end
    end
  end

  context "with an unknown event" do
    let(:event) { "canceled" }

    it "refuses it" do
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(result.error.messages).to eq(event: ["value_is_invalid"])
    end
  end

  context "without a Slack webhook" do
    let(:webhook_url) { "" }

    it "posts nothing" do
      expect(result).to be_success
      expect(a_request(:post, /hooks\.slack\.com/)).not_to have_been_made
    end
  end

  context "when Slack is unavailable" do
    before { stub_request(:post, webhook_url).to_return(status: 503) }

    it "raises a delivery error, so the job retries" do
      expect { result }.to raise_error(described_class::DeliveryError)
    end
  end

  context "when Slack refuses the message" do
    before { stub_request(:post, webhook_url).to_return(status: 400) }

    it "fails without a retry" do
      expect(result.error.code).to eq("slack_notification_failed")
    end
  end
end
