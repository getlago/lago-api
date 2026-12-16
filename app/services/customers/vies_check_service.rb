# frozen_string_literal: true

module Customers
  class ViesCheckService < BaseService
    include Customers::Concerns::EuTaxCodeResolver

    Result = BaseResult[:tax_code, :vies_check, :pending_vies_check, :stale]

    def initialize(customer:, tax_identification_number: nil)
      @customer = customer
      @tax_identification_number = tax_identification_number.nil? ? customer.tax_identification_number : tax_identification_number

      super
    end

    def call
      return result.not_allowed_failure!(code: "eu_tax_not_applicable") unless customer.billing_entity.eu_tax_management

      return mark_stale! if stale?

      vies_api_response = check_vies

      customer.with_lock do
        if current_vies_check?
          result.tax_code = if vies_api_response.present?
            process_vies_tax(vies_api_response)
          else
            process_not_vies_tax
          end

          SendWebhookJob.perform_after_commit(
            "customer.vies_check",
            customer,
            vies_check: vies_api_response.presence || error_vies_check
          )

          result.vies_check = vies_api_response.presence || error_vies_check
          delete_pending_vies_check_if_exists
        else
          mark_stale!
        end
      end

      result
    rescue Valvat::LookupError, *PendingViesCheck::NETWORK_ERRORS => e
      # Any lookup or transport failure must go through handle_error: it records the attempt and
      # lets ViesCheckJob schedule a retry. An unrescued error would kill the retry chain.
      handle_error(e)
    end

    private

    attr_reader :customer, :tax_identification_number

    def handle_error(e)
      customer.with_lock do
        if current_vies_check?
          pending_vies_check = create_or_update_pending_vies_check(e)

          # Unmapped VIES faults may never clear on their own, so keep them visible while retrying.
          if pending_vies_check.last_error_type == "unknown"
            Sentry.capture_exception(e, extra: {customer_id: customer.id, attempts_count: pending_vies_check.attempts_count})
          end

          SendWebhookJob.perform_after_commit(
            "customer.vies_check",
            customer,
            vies_check: error_vies_check.merge(error: e.message)
          )

          result.pending_vies_check = pending_vies_check
          result.service_failure!(code: "vies_check_failed", message: e.message)
        else
          mark_stale!
        end
      end

      result
    end

    def mark_stale!
      result.stale = true
      result.service_failure!(code: "vies_check_stale", message: "VAT number changed during the VIES check")
    end

    def stale?
      customer.reload
      !current_vies_check?
    end

    def current_vies_check?
      return false unless customer.tax_identification_number == tax_identification_number

      pending_vies_check = customer.pending_vies_check
      pending_vies_check.nil? || pending_vies_check.tax_identification_number == tax_identification_number
    end

    def check_vies
      return nil if tax_identification_number.blank?

      # Just errors extended from Valvat::Lookup are raised, while Maintenances are not.
      # https://github.com/yolk/valvat/blob/master/README.md#handling-of-maintenance-errors
      # Check the Unavailable sheet per UE country.
      # https://ec.europa.eu/taxation_customs/vies/#/help
      Valvat.new(tax_identification_number).exists?(detail: true, raise_error: true)
    end

    def error_vies_check
      {
        valid: false,
        valid_format: is_valid_vat_number?(tax_identification_number)
      }
    end

    def create_or_update_pending_vies_check(exception)
      pending_check = PendingViesCheck.find_or_initialize_by(customer:)
      pending_check.assign_attributes(
        organization: customer.organization,
        billing_entity: customer.billing_entity,
        tax_identification_number: tax_identification_number,
        attempts_count: pending_check.attempts_count + 1,
        last_attempt_at: Time.current,
        last_error_type: PendingViesCheck.error_type_for(exception),
        last_error_message: exception.message
      )
      pending_check.save!
      pending_check
    end

    def delete_pending_vies_check_if_exists
      customer.pending_vies_check&.destroy!
    end
  end
end
