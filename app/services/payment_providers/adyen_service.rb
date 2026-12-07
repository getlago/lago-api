# frozen_string_literal: true

module PaymentProviders
  class AdyenService < BaseService
    Result = BaseResult[:adyen_provider]

    def create_or_update(**args)
      payment_provider_result = PaymentProviders::FindService.call(
        organization_id: args[:organization].id,
        code: args[:code],
        id: args[:id],
        payment_provider_type: "adyen"
      )

      # An update names its provider: an unknown id must not fall back to the code lookup or create a provider.
      if args[:id].present? && payment_provider_result.payment_provider&.id != args[:id]
        return result.not_found_failure!(resource: "adyen_provider")
      end

      adyen_provider = if payment_provider_result.success?
        payment_provider_result.payment_provider
      else
        PaymentProviders::AdyenProvider.new(
          organization_id: args[:organization].id,
          code: args[:code]
        )
      end

      old_code = adyen_provider.code

      adyen_provider.api_key = args[:api_key] if args.key?(:api_key) && !Types::ObfuscatedStringType.obfuscated?(args[:api_key])
      adyen_provider.code = args[:code] if args.key?(:code)
      adyen_provider.name = args[:name] if args.key?(:name)
      adyen_provider.merchant_account = args[:merchant_account] if args.key?(:merchant_account)
      adyen_provider.live_prefix = args[:live_prefix] if args.key?(:live_prefix)
      adyen_provider.hmac_key = args[:hmac_key] if hmac_key_replaced?(adyen_provider, args)
      adyen_provider.success_redirect_url = args[:success_redirect_url] if args.key?(:success_redirect_url)
      ApplicationRecord.transaction do
        if live_credentials_in_sandbox?(adyen_provider)
          refuse_sandbox_credentials(field: :live_prefix)
        else
          adyen_provider.save!

          if payment_provider_code_changed?(adyen_provider, old_code, args)
            adyen_provider.customers.update_all(payment_provider_code: args[:code], updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
          end

          result.adyen_provider = adyen_provider
          result
        end
      end
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    # A masked key is the value the form displayed. A blank key on an existing provider would make every incoming
    # webhook fail the signature check, so the update keeps the stored one.
    def hmac_key_replaced?(adyen_provider, args)
      return false unless args.key?(:hmac_key)
      return false if Types::ObfuscatedStringType.obfuscated?(args[:hmac_key])

      adyen_provider.new_record? || args[:hmac_key].present?
    end
  end
end
