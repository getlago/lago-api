# frozen_string_literal: true

require "csv"
require_relative "../../task_prompt"

# rubocop:disable Rails/Output,Rails/Exit
namespace :recipes do
  namespace :organizations do
    desc "Terminate a churned organization: destroy webhook endpoints, terminate subscriptions, expire API keys, " \
      "revoke SCIM tokens"
    task terminate: :environment do
      organization = TaskPrompt.ask_for_organization

      webhook_endpoint_count = organization.webhook_endpoints.count
      active_sub_count = organization.subscriptions.active.count
      pending_sub_count = organization.subscriptions.pending.count
      api_key_count = organization.api_keys.active.count
      scim_token_count = organization.scim_tokens.count

      total = webhook_endpoint_count + active_sub_count + pending_sub_count + api_key_count + scim_token_count
      if total.zero?
        puts "Nothing to do: no webhook endpoints, subscriptions, active API keys, or SCIM tokens for #{organization.name}."
        next
      end

      puts ""
      puts "Org churn cleanup for #{organization.name} (#{organization.id}):"
      puts "  - #{webhook_endpoint_count} webhook endpoint(s) (hard-deleted first to silence outgoing webhooks)"
      puts "  - #{active_sub_count} active subscription(s) (terminated synchronously)"
      puts "  - #{pending_sub_count} pending subscription(s) (canceled)"
      puts "  - #{api_key_count} active API key(s) (force-expired, no destroy mailer)"
      puts "  - #{scim_token_count} SCIM token(s) (revoked)"
      puts ""
      puts "Order: webhook endpoints → subscriptions → API keys → SCIM tokens."
      puts "This is irreversible. Aborts on the first failure."
      TaskPrompt.confirm!("Continue? (y/n): ")

      organization.webhook_endpoints.find_each.with_index(1) do |endpoint, index|
        prefix = "[webhook #{index}/#{webhook_endpoint_count}]"
        result = WebhookEndpoints::DestroyService.call(webhook_endpoint: endpoint)
        if result.failure?
          abort "#{prefix} Failed to destroy #{endpoint.webhook_url}: #{result.error}"
        end
        puts "#{prefix} Destroyed #{endpoint.webhook_url}"
      end

      organization.subscriptions.active.find_each.with_index(1) do |subscription, index|
        prefix = "[active sub #{index}/#{active_sub_count}]"
        result = Subscriptions::TerminateService.call(subscription:, async: false)
        if result.failure?
          abort "#{prefix} Failed to terminate #{subscription.id}: #{result.error}"
        end
        puts "#{prefix} Terminated #{subscription.id}"
      end

      organization.subscriptions.pending.find_each.with_index(1) do |subscription, index|
        prefix = "[pending sub #{index}/#{pending_sub_count}]"
        result = Subscriptions::TerminateService.call(subscription:, async: false)
        if result.failure?
          abort "#{prefix} Failed to cancel #{subscription.id}: #{result.error}"
        end
        puts "#{prefix} Canceled #{subscription.id}"
      end

      organization.api_keys.active.find_each.with_index(1) do |key, index|
        prefix = "[api key #{index}/#{api_key_count}]"
        result = ApiKeys::DestroyService.call(key, force: true)
        if result.failure?
          abort "#{prefix} Failed to expire #{key.name}: #{result.error}"
        end
        puts "#{prefix} Expired #{key.name} (••••#{key.value.last(4)})"
      end

      organization.scim_tokens.find_each.with_index(1) do |scim_token, index|
        scim_token.discard!
        puts "[SCIM token #{index}/#{scim_token_count}] Revoked #{scim_token.name}"
      end

      puts ""
      puts "Done. #{organization.name} cleanup complete."
    end

    desc "List the billing periods skipped while an organization was deactivated, so they can be billed by hand"
    task skipped_billing_periods: :environment do
      Rails.logger.level = Logger::Severity::ERROR

      organization = TaskPrompt.ask_for_organization
      abort "#{organization.name} was never reactivated: no skipped period." if organization.billing_pauses.none?
      if organization.billing_pauses.unsettled.exists?
        abort "The last reactivation of #{organization.name} is still being processed: run the task again later."
      end

      periods = Organizations::SkippedBillingPeriodsService.call!(organization:).periods
      if periods.empty?
        puts "No billing period was skipped."
        next
      end

      default_path = Rails.root.join("tmp", "skipped_billing_periods_#{organization.id}_#{Time.current.to_i}.csv").to_s
      csv_path = TaskPrompt.ask("CSV output path [#{default_path}]: ")
      csv_path = default_path if csv_path.empty?

      content = CSV.generate do |csv|
        csv << periods.first.to_h.keys
        periods.each do |period|
          csv << period.to_h.values.map do |value|
            case value
            when Time then value.utc.iso8601
            when Array then value.join(" ")
            else value
            end
          end
        end
      end
      File.write(csv_path, content)

      puts ""
      puts content
      puts ""
      puts "#{periods.size} skipped period(s), #{periods.count { it.events_before_deactivation_count.positive? }} with " \
        "usage from before the deactivation."
      puts "CSV: #{csv_path}"
    end
  end
end
# rubocop:enable Rails/Output,Rails/Exit
