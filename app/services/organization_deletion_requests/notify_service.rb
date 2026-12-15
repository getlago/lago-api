# frozen_string_literal: true

module OrganizationDeletionRequests
  # Posts a transition of a deletion request to the CS Admin Slack channel. It names ids, dates and counts only,
  # never the organization's name: the organization may be gone, and the request keeps no customer data.
  class NotifyService < BaseService
    Result = BaseResult

    EVENTS = %w[held purging purged failed].freeze

    class DeliveryError < StandardError; end

    def initialize(deletion_request:, event:)
      @deletion_request = deletion_request
      @event = event.to_s
      super
    end

    def call
      return result.single_validation_failure!(field: :event, error_code: "value_is_invalid") unless EVENTS.include?(event)

      webhook_url = ENV.fetch("CS_ADMIN_SLACK_WEBHOOK_URL", nil)
      return result if webhook_url.blank?

      LagoHttpClient::Client.new(webhook_url, open_timeout: 5, read_timeout: 10, write_timeout: 10)
        .post_with_response({blocks: [{type: "section", text: {type: "mrkdwn", text: message_text}}]}, {})

      result
    rescue LagoHttpClient::HttpError => e
      message = "Slack notification failed for deletion request #{deletion_request.id}: HTTP #{e.error_code}"
      raise DeliveryError, message, cause: nil if e.error_code.to_i == 429 || e.error_code.to_i >= 500

      result.service_failure!(code: "slack_notification_failed", message:)
    rescue *LagoHttpClient::Client::TRANSIENT_ERROR_CLASSES => e
      raise DeliveryError, "Slack notification failed for deletion request #{deletion_request.id}: #{e.class}", cause: nil
    end

    private

    attr_reader :deletion_request, :event

    def message_text
      subject = "organization `#{deletion_request.organization_id}` (request `#{deletion_request.id}`)"

      case event
      when "held"
        "[⏸️ Purge held] #{subject}: #{reason}. It starts once this is settled, checked every hour."
      when "purging"
        "[🧹 Purge started] #{subject}, attempt #{deletion_request.attempts}. Stop its Data Pipeline sync if it has one."
      when "purged"
        "[✅ Purged] #{subject}: #{deleted_rows} rows deleted."
      when "failed"
        "[❌ Purge failed] #{subject}, attempt #{deletion_request.attempts}: #{reason}."
      end
    end

    def reason
      details = deletion_request.last_error || {}
      details.values_at("reason", "class", "message", "sqlstate", "table").compact.join(", ")
    end

    def deleted_rows
      deletion_request.deleted_counts.values.sum
    end
  end
end
