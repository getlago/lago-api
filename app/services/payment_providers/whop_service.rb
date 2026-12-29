# frozen_string_literal: true

module PaymentProviders
  class WhopService < BaseService
    Result = BaseResult[:whop_provider]

    def create_or_update(**args)
      payment_provider_result = PaymentProviders::FindService.call(
        organization_id: args[:organization].id,
        code: args[:code],
        id: args[:id],
        payment_provider_type: "whop"
      )

      return result.not_found_failure!(resource: "whop_provider") if unknown_update_id?(args, payment_provider_result)

      whop_provider = if payment_provider_result.success?
        payment_provider_result.payment_provider
      else
        PaymentProviders::WhopProvider.new(
          organization_id: args[:organization].id,
          code: args[:code]
        )
      end

      is_new = whop_provider.new_record?
      old_code = whop_provider.code

      whop_provider.api_key = args[:api_key] if api_key_replaced?(whop_provider, args)
      if is_new
        whop_provider.account_id = args[:account_id] if args.key?(:account_id)
        whop_provider.sandbox = args[:sandbox].present? if args.key?(:sandbox)
      end
      whop_provider.success_redirect_url = args[:success_redirect_url] if args.key?(:success_redirect_url)
      whop_provider.code = args[:code] if args.key?(:code)
      whop_provider.name = args[:name] if args.key?(:name)

      ApplicationRecord.transaction do
        if live_credentials_in_sandbox?(whop_provider)
          is_new ? refuse_sandbox_credentials(field: :api_key) : refuse_unavailable_in_sandbox
        else
          whop_provider.save!

          if payment_provider_code_changed?(whop_provider, old_code, args)
            whop_provider.customers.update_all(payment_provider_code: args[:code], updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
          end

          # Every save registers the webhook, which is idempotent: the URL carries the code, a key Whop refuses is
          # reported, and a registration Whop refused is tried again once the key is fixed on Whop.
          PaymentProviders::Whop::RegisterWebhookJob.perform_after_commit(whop_provider, SecureRandom.uuid)

          result.whop_provider = whop_provider
          result
        end
      end
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    # A create reusing a code keeps the stored key, and so does an update sending back the masked value the form displayed.
    def api_key_replaced?(whop_provider, args)
      return false unless args.key?(:api_key)
      return true if whop_provider.new_record?

      args[:id].present? && args[:api_key] != Types::ObfuscatedStringType.coerce_result(whop_provider.api_key, nil)
    end
  end
end
