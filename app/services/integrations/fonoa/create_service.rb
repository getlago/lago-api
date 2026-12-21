# frozen_string_literal: true

require "csv"

module Integrations
  module Fonoa
    class CreateService < Integrations::CreateService
      THIRD_PARTY = "fonoa_tax_codes"
      DOWNLOAD_TIMEOUT = 10
      DOWNLOAD_ERRORS = [
        LagoHttpClient::HttpError,
        URI::InvalidURIError,
        Net::WriteTimeout,
        IOError,
        *LagoHttpClient::Client::TRANSIENT_ERROR_CLASSES,
        *LagoHttpClient::Client::CONNECT_FALLBACK_ERRORS
      ].uniq.freeze
      BYTE_ORDER_MARK = "\uFEFF"
      SANDBOX_REQUIRES_TEST_CREDENTIALS = "sandbox_requires_test_credentials"

      class InvalidFile < StandardError; end

      def call(**args)
        organization = Organization.find_by(id: args[:organization_id])

        return result.forbidden_failure!(code: "premium_integration_missing") unless organization&.fonoa_enabled?

        url = ENV["LAGO_FONOA_TAX_CODES_URL"]
        return result.forbidden_failure!(code: "fonoa_tax_codes_not_configured") if url.blank?

        integration = Integrations::FonoaIntegration.new(
          organization:,
          name: args[:name],
          code: args[:code],
          api_key: args[:api_key],
          environment: args[:environment],
          lookup_enabled: args[:lookup_enabled]
        )
        # Checked before the download, so invalid input gets its own errors without a request to the file host.
        return result.record_validation_failure!(record: integration) unless integration.valid?
        # Checked again under the lock below: this early answer only saves the download.
        return sandbox_failure if organization.sandbox? && integration.environment == "production"

        connection = Integrations::Fonoa::ConnectionCheckService.call(integration:)
        return result.fail_with_error!(connection.error) unless connection.success?

        # Downloaded before any write, so a failure leaves nothing behind.
        codes = parse(download(url))

        ActiveRecord::Base.transaction do
          if production_in_sandbox?(integration)
            sandbox_failure
          else
            integration.save!
            # Bulk insert: parse already checked every row.
            IntegrationItem.insert_all!(rows(integration, codes)) # rubocop:disable Rails/SkipsModelValidations
            result.integration = integration
          end
        end

        result
      rescue ActiveRecord::RecordInvalid => e
        result.record_validation_failure!(record: e.record)
      rescue ActiveRecord::RecordNotUnique => e
        unique_index_failure!(e, "index_integrations_on_code_and_organization_id" => :code)
      rescue InvalidFile => e
        result.third_party_failure!(third_party: THIRD_PARTY, error_code: "tax_codes_file_invalid", error_message: e.message)
      rescue *DOWNLOAD_ERRORS => e
        # HttpError#message includes the URL, which must not reach the error.
        reason = e.is_a?(LagoHttpClient::HttpError) ? "HTTP #{e.error_code}" : e.class.name
        result.third_party_failure!(third_party: THIRD_PARTY, error_code: "tax_codes_download_failed", error_message: reason)
      end

      private

      # A sandbox is never billed, so it only connects the Fonoa test environment. The organization is locked as
      # Organizations::LinkSandboxService locks it, so a link either sees this integration or is seen here.
      def production_in_sandbox?(integration)
        return false unless integration.organization

        Organizations::SandboxLockService.call!(organization: integration.organization, allow_sandbox: true)
        integration.organization.sandbox? && integration.environment == "production"
      end

      def sandbox_failure
        result.single_validation_failure!(field: :environment, error_code: SANDBOX_REQUIRES_TEST_CREDENTIALS)
      end

      def download(url)
        # The client builds the request from the URL path, raises ArgumentError on an empty one, and drops the query,
        # which is passed again as params (a published spreadsheet link ends in ?output=csv).
        uri = URI(url)
        raise URI::InvalidURIError unless uri.is_a?(URI::HTTP) && uri.path.present?

        params = uri.query.present? ? URI.decode_www_form(uri.query) : nil
        LagoHttpClient::Client.new(url, open_timeout: DOWNLOAD_TIMEOUT, read_timeout: DOWNLOAD_TIMEOUT)
          .get(params:, json: false)
          .body
      end

      def parse(body)
        # Spreadsheet exports often start with a byte order mark, which would hide the "code" header.
        table = CSV.parse(
          body.to_s.dup.force_encoding(Encoding::UTF_8).delete_prefix(BYTE_ORDER_MARK),
          headers: true,
          skip_blanks: true
        )
        raise InvalidFile, "missing code or label header" unless (%w[code label] - table.headers).empty?

        # Spreadsheet exports write empty rows as lines of commas.
        filled_rows = table.reject { |row| row.fields.all?(&:blank?) }
        codes = filled_rows.map { |row| [row["code"].to_s.strip, row["label"].to_s.strip] }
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
