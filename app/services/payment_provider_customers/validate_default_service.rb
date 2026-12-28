# frozen_string_literal: true

module PaymentProviderCustomers
  class ValidateDefaultService < BaseService
    include Customers::PaymentProviderFinder

    Result = BaseResult

    def initialize(organization:, params:, customer: nil, new_customer: false, api_version: :v2)
      @organization = organization
      @params = params
      @customer = customer
      @new_customer = new_customer
      @api_version = api_version

      super
    end

    def call
      if lookup_required?
        required_payment_provider_for(
          organization_id: organization.id,
          type: params[:payment_provider],
          code: payment_provider_code
        )
      end

      result
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    end

    private

    attr_reader :organization, :params, :customer, :new_customer, :api_version

    def lookup_required?
      return api_context? && params[:payment_provider].present? unless v1?
      return false if params[:payment_provider].blank?
      return api_context? if new_connection?
      return false if new_customer

      payment_provider_changes?
    end

    def new_connection?
      (params[:sync_with_provider].present? || params[:provider_customer_id].present?) &&
        customer&.provider_customer&.provider_customer_id.nil?
    end

    def payment_provider_changes?
      type = params[:payment_provider]
      code = payment_provider_code
      Customer::PAYMENT_PROVIDERS.include?(type) && code.present? &&
        [type, code] != [customer.payment_provider, customer.payment_provider_code]
    end

    def payment_provider_code
      params.key?(:payment_provider_code) ? params[:payment_provider_code] : customer&.payment_provider_code
    end

    def v1?
      api_version == :v1
    end
  end
end
