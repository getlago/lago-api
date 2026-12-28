# frozen_string_literal: true

module PaymentProviderCustomers
  class ValidateDefaultService < BaseService
    include Customers::PaymentProviderFinder

    Result = BaseResult

    def initialize(organization:, params:, customer: nil)
      @organization = organization
      @params = params
      @customer = customer

      super
    end

    def call
      if lookup_required?
        required_payment_provider_for(
          organization_id: organization.id,
          type: payment_provider_type,
          code: payment_provider_code
        )
      end

      result
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    end

    private

    attr_reader :organization, :params, :customer

    def lookup_required?
      # create
      api_context? && payment_provider_type.present?
    end

    def payment_provider_type
      params.key?(:payment_provider) ? params[:payment_provider] : customer&.payment_provider
    end

    def payment_provider_code
      params.key?(:payment_provider_code) ? params[:payment_provider_code] : customer&.payment_provider_code
    end
  end
end
