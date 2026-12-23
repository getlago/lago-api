# frozen_string_literal: true

module PaymentProviders
  module Stripe
    module Customers
      class CreateService < BaseService
        Result = BaseResult[:provider_customer]

        def initialize(customer:, payment_provider_id:, params:, async: true, allow_shared_payment_token: false)
          @customer = customer
          @payment_provider_id = payment_provider_id
          @params = params || {}
          @async = async
          @allow_shared_payment_token = allow_shared_payment_token

          super
        end

        def call
          provider_customer = PaymentProviderCustomers::StripeCustomer.find_by(
            customer: customer.id,
            payment_provider_id:
          )
          provider_customer ||= PaymentProviderCustomers::StripeCustomer.new(
            customer_id: customer.id,
            payment_provider_id:,
            organization_id: organization.id
          )

          if adds_shared_payment_token?(provider_customer) && !allow_shared_payment_token
            return result.single_validation_failure!(field: :provider_payment_methods, error_code: "value_is_invalid")
          end

          if params.key?(:provider_customer_id)
            provider_customer.provider_customer_id = params[:provider_customer_id].presence
          end

          if params.key?(:sync_with_provider)
            provider_customer.sync_with_provider = params[:sync_with_provider].presence
          end

          lacked_customer_balance = provider_customer.persisted? && !provider_customer.customer_balance?
          provider_customer = handle_provider_payment_methods(provider_customer:, params:)
          # Locked so a running funding instructions sync cannot attach the section again after the detach.
          ::Customers::LockService.call!(customer:, scope: :funding_instructions) do
            provider_customer.save!
            detach_funding_instructions_section(provider_customer)
          end

          result.provider_customer = provider_customer
          sync_funding_instructions if lacked_customer_balance

          if should_create_provider_customer?
            create_customer_on_provider_service(async)
          elsif should_generate_checkout_url?
            generate_checkout_url(async)
          end

          if should_fetch_payment_method?
            FetchDefaultPaymentMethodJob.perform_later(provider_customer)
          end

          result
        rescue ActiveRecord::RecordInvalid => e
          result.record_validation_failure!(record: e.record)
        end

        private

        attr_accessor :customer, :payment_provider_id, :params, :async, :allow_shared_payment_token

        delegate :organization, to: :customer

        def adds_shared_payment_token?(provider_customer)
          Array(params[:provider_payment_methods]).map(&:to_s).include?("shared_payment_token") &&
            !(provider_customer.persisted? && provider_customer.provider_payment_methods.include?("shared_payment_token"))
        end

        def handle_provider_payment_methods(provider_customer:, params:)
          provider_payment_methods = (params || {})[:provider_payment_methods]

          if provider_customer.persisted?
            provider_customer.provider_payment_methods = provider_payment_methods if provider_payment_methods.present?
          else
            provider_customer.provider_payment_methods = provider_payment_methods.presence || %w[card]
          end

          provider_customer
        end

        # The bank transfer section is only attached for customer_balance, so it must not stay on later invoices once
        # that method is gone. Only the join is removed: the section is reused if customer_balance comes back.
        def detach_funding_instructions_section(provider_customer)
          return if provider_customer.customer_balance?

          funding_sections = organization.system_generated_invoice_custom_sections
            .where(code: PaymentProviderCustomers::Stripe::SyncFundingInstructionsService.section_code(customer))
          customer.applied_invoice_custom_sections.where(invoice_custom_section: funding_sections).destroy_all

          customer.system_generated_invoice_custom_sections.reset
          customer.applied_invoice_custom_sections.reset
        end

        # StripeService#update only syncs when the request carries provider_customer_id, so a switch back to
        # customer_balance without it would leave the section detached. As in StripeService, only a customer that
        # currently pays through Stripe gets the section.
        def sync_funding_instructions
          provider_customer = result.provider_customer
          if customer.payment_provider == "stripe" && provider_customer.funding_instructions_syncable?
            PaymentProviderCustomers::StripeSyncFundingInstructionsJob.perform_after_commit(provider_customer)
          end
        end

        def create_customer_on_provider_service(async)
          return PaymentProviderCustomers::StripeCreateJob.perform_later(result.provider_customer) if async

          PaymentProviderCustomers::StripeCreateJob.perform_now(result.provider_customer)
        end

        def generate_checkout_url(async)
          return PaymentProviderCustomers::StripeCheckoutUrlJob.perform_after_commit(result.provider_customer) if async

          PaymentProviderCustomers::StripeCheckoutUrlJob.perform_now(result.provider_customer)
        end

        def should_create_provider_customer?
          # NOTE: the customer does not exists on the service provider
          # and the customer id was not removed from the customer
          # customer sync with provider setting is set to true
          !result.provider_customer.provider_customer_id? &&
            !result.provider_customer.provider_customer_id_previously_changed? &&
            result.provider_customer.sync_with_provider.present?
        end

        def should_generate_checkout_url?
          !result.provider_customer.id_previously_changed?(from: nil) && # it was not created but updated
            result.provider_customer.provider_customer_id_previously_changed? &&
            result.provider_customer.provider_customer_id? &&
            result.provider_customer.sync_with_provider.blank? &&
            result.provider_customer.provider_payment_methods_require_setup?
        end

        def should_fetch_payment_method?
          !should_create_provider_customer? &&
            !result.provider_customer.shared_payment_token_only? &&
            customer.payment_methods.empty? &&
            result.provider_customer.provider_customer_id?
        end
      end
    end
  end
end
