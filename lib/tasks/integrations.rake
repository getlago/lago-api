# frozen_string_literal: true

namespace :integrations do
  desc "Tag every Nango connection with the id of its organization. Connection ids found in several " \
    "organizations are reported and left untouched. " \
    "Usage: rake integrations:tag_nango_connections (DRY_RUN=false to write the tags)."
  task tag_nango_connections: :environment do
    dry_run = ENV.fetch("DRY_RUN", "true") != "false"
    mode = dry_run ? "DRY RUN" : "LIVE"
    totals = Hash.new(0)

    integrations = Integrations::BaseIntegration
      .where(type: Integrations::Aggregator::BaseService::NANGO_INTEGRATION_TYPES.values)
      .to_a
      .select { |integration| integration.connection_id.present? }

    # The connection id is encrypted: it is compared in memory and never printed.
    shared = integrations
      .group_by(&:connection_id)
      .select { |_, list| list.map(&:organization_id).uniq.size > 1 }

    puts "Tagging Nango connections [#{mode}]: #{integrations.size} integrations, #{shared.size} shared connection ids"

    shared.each_value do |list|
      totals[:shared] += list.size
      puts "  SHARED across organizations, needs a manual review: " \
        "#{list.map { |integration| "#{integration.type}:#{integration.id} (org #{integration.organization_id})" }.join(", ")}"
    end

    integrations.each do |integration|
      next if shared.key?(integration.connection_id)

      claim = Integrations::Aggregator::ClaimConnectionService.call(integration:, dry_run:, check_shared: false)

      label = "#{integration.type}:#{integration.id} (org #{integration.organization_id})"

      if claim.failure?
        totals[:failed] += 1
        puts "  FAILED #{label}: #{claim.error.message}"
      elsif claim.claimed
        totals[:tagged] += 1
        puts "  #{dry_run ? "WOULD TAG" : "TAGGED"} #{label}"
      else
        totals[:already_owned] += 1
        puts "  ALREADY OWNED #{label}"
      end
    end

    puts "Done [#{mode}]. #{totals.inspect}"
    puts "  (in DRY RUN, tagged counts the connections that would be tagged)" if dry_run
  end
end
