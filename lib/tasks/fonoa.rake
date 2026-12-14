# frozen_string_literal: true

require "csv"

namespace :fonoa do
  desc "Import Fonoa tax category codes from a CSV (columns: code, label) into a Fonoa integration. " \
    "Usage: INTEGRATION_ID=<id> FILE=<path> [DRY_RUN=false] rake fonoa:import_tax_codes"
  task import_tax_codes: :environment do
    integration_id = ENV["INTEGRATION_ID"]
    path = ENV["FILE"]
    abort "Usage: INTEGRATION_ID=<id> FILE=<path> [DRY_RUN=false] rake fonoa:import_tax_codes" if integration_id.blank? || path.blank?
    abort "File not found: #{path}" unless File.exist?(path)

    dry_run = ENV.fetch("DRY_RUN", "true") != "false"
    # Spreadsheet exports often start with a byte order mark, which would hide the "code" header.
    table = CSV.read(path, headers: true, encoding: "bom|utf-8")
    abort "The CSV must have the headers code,label" unless (%w[code label] - table.headers).empty?

    codes = table.map { |row| {code: row["code"], label: row["label"]} }

    result = Integrations::Fonoa::ImportTaxCodesService.call(integration_id:, codes:, dry_run:)

    if result.failure?
      error = result.error
      message = if error.respond_to?(:messages) then error.messages.to_json
      elsif error.respond_to?(:resource) then "#{error.resource} not found"
      else error.message
      end
      abort "Import failed: #{message}"
    end

    puts(dry_run ? "DRY RUN (nothing written, use DRY_RUN=false to apply)" : "LIVE")
    result.added.each { |code| puts "+ #{code}" }
    result.removed.each { |code| puts "- #{code}" }
    puts "#{result.added.size} added, #{result.removed.size} removed"
  end
end
