# frozen_string_literal: true

module PaymentProviders
  class CheckoutComService < BaseService
    Result = BaseResult[:checkout_com_provider]

    def create_or_update(**args)
      payment_provider_result = PaymentProviders::FindService.call(
        organization_id: args[:organization].id,
        code: args[:code],
        id: args[:id],
        payment_provider_type: "checkout_com"
      )
      if unknown_update_id?(args, payment_provider_result)
        return result.not_found_failure!(resource: "checkout_com_provider")
      end

      checkout_com_provider = if payment_provider_result.success?
        payment_provider_result.payment_provider
      else
        PaymentProviders::CheckoutComProvider.new(
          organization_id: args[:organization].id,
          code: args[:code]
        )
      end

      old_code = checkout_com_provider.code

      if args.key?(:secret_key) && !Types::ObfuscatedStringType.obfuscated?(args[:secret_key])
        checkout_com_provider.secret_key = args[:secret_key]
      end
      if args.key?(:webhook_secret) && !Types::ObfuscatedStringType.obfuscated?(args[:webhook_secret])
        checkout_com_provider.webhook_secret = args[:webhook_secret]
      end
      checkout_com_provider.api_prefix = args[:api_prefix] if args.key?(:api_prefix)
      checkout_com_provider.processing_channel_id = args[:processing_channel_id] if args.key?(:processing_channel_id)
      checkout_com_provider.success_redirect_url = args[:success_redirect_url] if args.key?(:success_redirect_url)
      checkout_com_provider.code = args[:code] if args.key?(:code)
      checkout_com_provider.name = args[:name] if args.key?(:name)

      ApplicationRecord.transaction do
        if live_credentials_in_sandbox?(checkout_com_provider)
          refuse_sandbox_credentials(field: :secret_key)
        else
          checkout_com_provider.save!
          if payment_provider_code_changed?(checkout_com_provider, old_code, args)
            checkout_com_provider.customers.update_all(payment_provider_code: args[:code], updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
          end

          result.checkout_com_provider = checkout_com_provider
          result
        end
      end
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end
  end
end
