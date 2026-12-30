# frozen_string_literal: true

namespace :migrations do
  desc "Backfill fixed billing segments after all billing workers save units (DRY_RUN=true by default)"
  task billing_operation_segment_units: :environment do
    dry_run = ENV.fetch("DRY_RUN", "true") != "false"
    organizations = Organization.all
    organizations = organizations.where(id: ENV["ORGANIZATION_ID"]) if ENV["ORGANIZATION_ID"].present?
    blocked = 0

    organizations.find_each do |organization|
      missing_units = BillingOperationSegment.where(organization:, units: nil)
      operations = organization.billing_operations.where(id: missing_units.select(:billing_operation_id),
        action_type: %w[renew_fixed_advance close_fixed_arrears], cancelled_at: nil)

      operations.find_each do |operation|
        operation.with_lock do
          rows = missing_units.where(billing_operation_id: operation.id)
          next if operation.cancelled_at? || (operation.processed_at? && !operation.invoice_id?) || !rows.exists?

          term = operation.contract_rate_card.initial_term
          if operation.invoice_id && operation.processed_at && (!term || term.updated_at > operation.processed_at)
            puts "BLOCKED operation=#{operation.id}: cannot verify units at the time of billing"
            blocked += 1
            next
          end

          units = term&.units || 0.to_d
          puts "#{dry_run ? "DRY RUN" : "BACKFILL"} operation=#{operation.id} units=#{units}"
          rows.update_all(units:) unless dry_run # rubocop:disable Rails/SkipsModelValidations, Lago/UpdateAllUpdatedAt -- restore the original pricing input
        end
      end
    end
    raise "#{blocked} billing operations require review" if blocked.positive?
  end
end
