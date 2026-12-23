# frozen_string_literal: true

module PaymentMethods
  class SetAsDefaultService < BaseService
    Result = BaseResult[:payment_method]

    def initialize(payment_method:)
      @payment_method = payment_method

      super
    end

    def call
      return result.not_found_failure!(resource: "payment_method") unless payment_method
      return result.not_allowed_failure!(code: "single_use_payment_method") if payment_method.shared_payment_token?
      if payment_method.is_default?
        result.payment_method = payment_method
        return result
      end

      ActiveRecord::Base.transaction do
        Customers::LockService.call(customer: payment_method.customer, scope: :payment_method) do
          demoted_payment_methods.update_all(is_default: false, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
          payment_method.update!(is_default: true)
        end
      end

      result.payment_method = payment_method

      result
    rescue BaseLockService::FailedToAcquireLock => e
      result.lock_acquisition_failure!(message: e.message, error: e)
    end

    private

    attr_reader :payment_method

    # With multi_connection, each connection has its own default, as an invoice is charged only through
    # the methods of its connection. Methods without a connection share one default.
    def demoted_payment_methods
      scope = payment_method.customer.payment_methods.where.not(id: payment_method.id)

      if payment_method.organization.feature_flag_enabled?(:multi_connection)
        scope.where(payment_provider_customer_id: payment_method.payment_provider_customer_id)
      else
        scope
      end
    end
  end
end
