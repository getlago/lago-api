# frozen_string_literal: true

namespace :organizations do
  desc "Think couple times before running this!!! It will delete all the data related to invoices, credit notes and events"
  task :delete_invoices_data, [:org_id] => :environment do |_task, args|
    organization = Organization.find(args[:org_id])
    organization.invoices.find_each do |invoice|
      invoice.credit_notes.find_each do |credit_note|
        Credit.where(credit_note_id: credit_note.id).destroy_all
        WalletTransaction.where(credit_note_id: credit_note.id).destroy_all
        credit_note.destroy
      end
      invoice.fees.find_each do |fee|
        fee.adjusted_fee&.destroy
        fee.destroy
      end
      invoice.invoice_subscriptions.destroy_all
      AdjustedFee.where(invoice_id: invoice.id).destroy_all
      Credit.where(invoice_id: invoice.id).destroy_all
      X402::Settlement.where(invoice_id: invoice.id)
        .or(X402::Settlement.where(wallet_transaction_id: WalletTransaction.where(invoice_id: invoice.id).select(:id)))
        .destroy_all
      WalletTransaction.where(invoice_id: invoice.id).destroy_all
      invoice.destroy
    end

    organization.events.destroy_all
  end

  # The GDPR deletion of an organization on a self-hosted instance, which has no CS Admin: the same request and retry
  # as the admin mutations, through the same services. Dry runs unless DRY_RUN=false.
  desc "Request the deletion of an organization and its sandbox, purged 90 days later. " \
    "ORGANIZATION_ID=<uuid> REASON=<text> [DRY_RUN=false]"
  task request_deletion: :environment do
    dry_run = ENV.fetch("DRY_RUN", "true") != "false"
    reason = ENV["REASON"].to_s.strip
    abort("REASON is required") if reason.empty?

    organization = Organization.find_by(id: ENV["ORGANIZATION_ID"].to_s.strip)
    abort("Organization #{ENV["ORGANIZATION_ID"].inspect} not found") unless organization
    abort("Organization #{organization.id} is a sandbox: request the deletion of its production") if organization.sandbox?
    if (deletion_request = organization.deletion_request)
      abort("Organization #{organization.id} already has a #{deletion_request.status} deletion request #{deletion_request.id}")
    end

    sandbox = organization.sandbox_organization
    target = "organization #{organization.id} (#{organization.name})"
    target += " and its sandbox #{sandbox.id} (#{sandbox.name})" if sandbox

    if dry_run
      puts "Would request the deletion of #{target}: closed now, billing terminated, " \
        "purged after #{(Time.current + OrganizationDeletionRequest::PURGE_DELAY).iso8601}."
      puts "Run again with DRY_RUN=false to request it."
      next
    end

    result = Admin::RequestOrganizationDeletionService.call(
      actor: nil, organization:, organization_name: organization.name, reason:
    )
    abort("Deletion request refused: #{result.error.message}") unless result.success?

    deletion_request = result.deletion_request
    puts "Requested deletion #{deletion_request.id} of #{target}: purged after #{deletion_request.purge_at.iso8601}."
  end

  desc "Set the failed deletion request of an organization back to pending: its purge starts again within the hour. " \
    "ORGANIZATION_ID=<uuid> [DRY_RUN=false]"
  task retry_deletion: :environment do
    dry_run = ENV.fetch("DRY_RUN", "true") != "false"
    deletion_request = OrganizationDeletionRequest.find_by(organization_id: ENV["ORGANIZATION_ID"].to_s.strip)
    abort("No deletion request for organization #{ENV["ORGANIZATION_ID"].inspect}") unless deletion_request
    unless deletion_request.failed?
      abort("Deletion request #{deletion_request.id} is #{deletion_request.status}: only a failed request can be retried")
    end

    if dry_run
      puts "Would set deletion request #{deletion_request.id} back to pending, failed at " \
        "#{deletion_request.failed_at&.iso8601} with #{deletion_request.last_error.to_json}."
      puts "Run again with DRY_RUN=false to retry it."
      next
    end

    result = Admin::RetryOrganizationDeletionService.call(actor: nil, deletion_request:, reason: nil)
    abort("Retry refused: #{result.error.message}") unless result.success?

    puts "Deletion request #{deletion_request.id} is pending again: its purge starts within the hour."
  end
end
