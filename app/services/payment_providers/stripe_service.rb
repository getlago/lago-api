# frozen_string_literal: true

module PaymentProviders
  class StripeService < BaseService
    Result = BaseResult[:stripe_provider]

    # TODO: Split into 2 dedicated `PaymentProviders::Stripe::(Create|Update)Service`
    def create_or_update(**args)
      payment_provider_result = PaymentProviders::FindService.call(
        organization_id: args[:organization_id],
        code: args[:code],
        id: args[:id],
        payment_provider_type: "stripe"
      )

      return result.not_found_failure!(resource: "stripe_provider") if unknown_update_id?(args, payment_provider_result)

      stripe_provider = if payment_provider_result.success?
        payment_provider_result.payment_provider
      else
        PaymentProviders::StripeProvider.new(
          organization_id: args[:organization_id],
          code: args[:code]
        )
      end

      # Stripe gets the invoices of the product catalog only. An option that is already on stays as it is,
      # so its provider can still be edited after the flag is gone.
      turns_invoice_in_stripe_on = args.key?(:invoice_in_stripe) &&
        ActiveModel::Type::Boolean.new.cast(args[:invoice_in_stripe]) &&
        !stripe_provider.invoice_in_stripe
      if turns_invoice_in_stripe_on && !stripe_provider.organization&.product_catalog_enabled?
        return result.forbidden_failure!(code: "feature_unavailable")
      end

      is_new = stripe_provider.new_record?
      old_code = stripe_provider.code
      consent_before = stripe_provider.require_terms_of_service_consent
      webhook_events_before = stripe_provider.webhook_events

      # A masked key is the value the form displayed, so it is never stored. A blank key reaches the presence validation.
      # Only the update path, which sends an id, rotates the key of an existing provider: a create reusing a code keeps it.
      key_rotatable = is_new || args[:id].present?
      secret_key_changed = args.key?(:secret_key) &&
        key_rotatable &&
        !Types::ObfuscatedStringType.obfuscated?(args[:secret_key]) &&
        args[:secret_key] != stripe_provider.secret_key
      stripe_provider.secret_key = args[:secret_key] if secret_key_changed
      stripe_provider.code = args[:code] if args.key?(:code)
      stripe_provider.name = args[:name] if args.key?(:name)
      stripe_provider.success_redirect_url = args[:success_redirect_url] if args.key?(:success_redirect_url)
      stripe_provider.supports_3ds = args[:supports_3ds] if args.key?(:supports_3ds)
      stripe_provider.require_terms_of_service_consent = args[:require_terms_of_service_consent] if args.key?(:require_terms_of_service_consent)
      stripe_provider.seller_profile = args[:seller_profile].presence if args.key?(:seller_profile)
      stripe_provider.invoice_in_stripe = ActiveModel::Type::Boolean.new.cast(args[:invoice_in_stripe]) if args.key?(:invoice_in_stripe)
      ApplicationRecord.transaction do
        if live_credentials_in_sandbox?(stripe_provider)
          # Test credentials pass only where this call can replace the stored key.
          key_rotatable ? refuse_sandbox_credentials(field: :secret_key) : refuse_unavailable_in_sandbox
        else
          stripe_provider.save!
          ensure_invoicing_integration(stripe_provider) if stripe_provider.invoice_in_stripe

          if is_new
            PaymentProviders::Stripe::RegisterWebhookJob.perform_after_commit(stripe_provider)
          elsif secret_key_changed
            # Keeps the stored endpoint when the new key belongs to the same account, registers one otherwise.
            PaymentProviders::Stripe::RotateKeyWebhookJob.perform_after_commit(stripe_provider)
          end

          if !is_new && stripe_provider.require_terms_of_service_consent != consent_before
            # NOTE: the consent setting shapes the checkout payload, so outstanding payment links
            #       must be rebuilt with the new setting on the next generation.
            PaymentProviders::Stripe::ExpirePaymentIntentsJob.perform_after_commit(stripe_provider)
          end

          code_changed = payment_provider_code_changed?(stripe_provider, old_code, args)
          if code_changed
            stripe_provider.customers.update_all(payment_provider_code: args[:code], updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
            stripe_provider.organization.agent_storefront_integrations.with_payment_provider_code(old_code)
              .update_all(["settings = jsonb_set(settings, '{payment_provider_code}', to_jsonb(?::text)), updated_at = ?", args[:code], Time.current]) # rubocop:disable Rails/SkipsModelValidations
          end

          webhook_events_changed = stripe_provider.webhook_events != webhook_events_before
          # The option sent again, even unchanged, sends the endpoint again: after a refresh that Stripe refused,
          # saving once more is how the endpoint gets its events.
          option_sent = args.key?(:invoice_in_stripe)
          if (code_changed || webhook_events_changed || option_sent) && !secret_key_changed
            # Until this job is processed, the webhook endpoint returns a 400 error after a code change, and keeps
            # its previous events after a change of its events.
            # A new key goes through RotateKeyWebhookJob, which also sets the URL built from the new code and the events.
            PaymentProviders::Stripe::RefreshWebhookJob.perform_after_commit(stripe_provider)
          end

          result.stripe_provider = stripe_provider
          result
        end
      end
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    # The row that holds the connection's Stripe product mappings. Turning the option off keeps it, so the mappings
    # are still there when it is turned on again. A second request creating it at the same time gets the first one's row.
    def ensure_invoicing_integration(stripe_provider)
      code = Integrations::StripeInvoicingIntegration.code_for(stripe_provider.id)

      stripe_provider.organization.stripe_invoicing_integrations.find_or_create_by!(code:) do |integration|
        integration.name = stripe_provider.name
        integration.payment_provider_id = stripe_provider.id
      end
    end
  end
end
