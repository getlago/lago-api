# frozen_string_literal: true

require "csv"

module Integrations
  module Fonoa
    class CreateService < Integrations::CreateService
      THIRD_PARTY = "fonoa_tax_codes"
      DOWNLOAD_TIMEOUT = 10
      DOWNLOAD_ERRORS = [LagoHttpClient::HttpError, *LagoHttpClient::Client::TRANSIENT_ERROR_CLASSES].freeze
      BYTE_ORDER_MARK = "﻿"

      class InvalidFile < StandardError; end

      def call(**args)
        organization = Organization.find_by(id: args[:organization_id])

        return result.forbidden_failure! unless License.premium?

        url = ENV["LAGO_FONOA_TAX_CODES_URL"]
        return result.forbidden_failure!(code: "fonoa_tax_codes_not_configured") if url.blank?

        # Downloaded before any write, so a failure leaves nothing behind.
        codes = parse(download(url))

        integration = Integrations::FonoaIntegration.new(
          organization:,
          name: args[:name],
          code: args[:code],
          api_key: args[:api_key],
          environment: args[:environment],
          lookup_enabled: args[:lookup_enabled]
        )

        ActiveRecord::Base.transaction do
          integration.save!
          # Bulk insert: the file holds thousands of validated rows.
          IntegrationItem.insert_all!(rows(integration, codes)) # rubocop:disable Rails/SkipsModelValidations
        end

        result.integration = integration
        result
      rescue ActiveRecord::RecordInvalid => e
        result.record_validation_failure!(record: e.record)
      rescue InvalidFile => e
        result.third_party_failure!(third_party: THIRD_PARTY, error_code: "tax_codes_file_invalid", error_message: e.message)
      rescue *DOWNLOAD_ERRORS => e
        # HttpError#message includes the URL, which carries a secret.
        reason = e.is_a?(LagoHttpClient::HttpError) ? "HTTP #{e.error_code}" : e.class.name
        result.third_party_failure!(third_party: THIRD_PARTY, error_code: "tax_codes_download_failed", error_message: reason)
      end

      private

      def download(url)
        # The client sends only the URL path, so the query string (a token) goes through params.
        query = URI.decode_www_form(URI(url).query.to_s).presence

        LagoHttpClient::Client.new(url, open_timeout: DOWNLOAD_TIMEOUT, read_timeout: DOWNLOAD_TIMEOUT)
          .get(params: query, json: false)
          .body
      end

      def parse(body)
        # Spreadsheet exports often start with a byte order mark, which would hide the "code" header.
        table = CSV.parse(body.to_s.dup.force_encoding(Encoding::UTF_8).delete_prefix(BYTE_ORDER_MARK), headers: true)
        raise InvalidFile, "missing code or label header" unless (%w[code label] - table.headers).empty?

        codes = table.map { |row| [row["code"].to_s.strip, row["label"].to_s.strip] }
        raise InvalidFile, "no tax codes" if codes.empty?
        raise InvalidFile, "a row has no code" if codes.any? { |code, _| code.empty? }
        raise InvalidFile, "duplicated code" if codes.uniq(&:first).size != codes.size

        codes
      rescue CSV::MalformedCSVError, ArgumentError
        raise InvalidFile, "malformed CSV"
      end

      def rows(integration, codes)
        codes.map do |code, label|
          {
            organization_id: integration.organization_id,
            integration_id: integration.id,
            item_type: IntegrationItem.item_types[:tax],
            external_id: code,
            external_name: label
          }
        end
      end
    end
  end
end
