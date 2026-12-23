# frozen_string_literal: true

module PaymentProviders
  module Whop
    module Customers
      class CreateService < BaseService
        Result = BaseResult[:provider_customer]

        def initialize(customer:, payment_provider_id:, params:, async: true)
          @customer = customer
          @payment_provider_id = payment_provider_id
          @params = params || {}
          @async = async

          super
        end

        def call
          provider_customer = PaymentProviderCustomers::WhopCustomer.find_by(
            customer: customer.id,
            payment_provider_id:
          )
          provider_customer ||= PaymentProviderCustomers::WhopCustomer.new(
            customer_id: customer.id,
            payment_provider_id:,
            organization_id: organization.id
          )

          if params.key?(:provider_customer_id)
            provider_customer.provider_customer_id = params[:provider_customer_id].presence
            # A member entered by hand replaces whatever a setup link still out there would connect.
            provider_customer.setup_checkout_configuration_id = nil if provider_customer.provider_customer_id_changed?
          end

          synced_before = provider_customer.persisted? && provider_customer.sync_with_provider.present?
          if params.key?(:sync_with_provider)
            provider_customer.sync_with_provider = params[:sync_with_provider].presence
          end

          sync_requested = provider_customer.sync_with_provider.present? && !synced_before
          member_replaced = provider_customer.provider_customer_id_was.present? && provider_customer.provider_customer_id_changed?
          provider_customer.save!
          discard_payment_methods(provider_customer) if member_replaced

          result.provider_customer = provider_customer
          connect_on_provider if should_connect_on_provider?(sync_requested)

          result
        rescue ActiveRecord::RecordInvalid => e
          result.record_validation_failure!(record: e.record)
        end

        private

        attr_accessor :customer, :payment_provider_id, :params, :async

        delegate :organization, to: :customer

        # Methods saved by the previous member cannot be charged under the new one.
        def discard_payment_methods(provider_customer)
          provider_customer.payment_methods.find_each { |payment_method| PaymentMethods::DestroyService.call!(payment_method:) }
        end

        def connect_on_provider
          return PaymentProviderCustomers::WhopCreateJob.perform_later(result.provider_customer) if async

          PaymentProviderCustomers::WhopCreateJob.perform_now(result.provider_customer)
        end

        # A member entered by hand brings its saved payment method. A synced customer gets one setup link, when the sync
        # is asked for: Whop sets the member only once the buyer saves a method, and each update must not send a new link.
        def should_connect_on_provider?(sync_requested)
          provider_customer = result.provider_customer
          return provider_customer.provider_customer_id_previously_changed? if provider_customer.provider_customer_id?

          !provider_customer.provider_customer_id_previously_changed? && sync_requested
        end
      end
    end
  end
end
