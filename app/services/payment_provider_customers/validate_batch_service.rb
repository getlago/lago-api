# frozen_string_literal: true

module PaymentProviderCustomers
  class ValidateBatchService < BaseService
    Result = BaseResult

    def initialize(organization:, payment_provider_customers:, customer: nil)
      @organization = organization
      @customer = customer
      @params_list = payment_provider_customers&.map { |c| c.to_h.deep_symbolize_keys } || []

      super
    end

    def call
      errors = {}

      params_list.each_with_index do |params, index|
        field, code = item_error(params)
        errors[ValidationFailure.item_field(:payment_provider_customers, index, field)] = [code] if field
      end

      if errors.any?
        result.validation_failure!(errors:)
      else
        result
      end
    end

    private

    attr_reader :organization, :customer, :params_list

    def item_error(params)
      if params[:id].present?
        [:id, "value_is_invalid"] unless connection_exists?(params[:id])
      elsif params[:code] != BaseCustomer::MANUAL_CODE
        payment_provider_error(params)
      end
    end

    def connection_exists?(id)
      customer.present? && customer.payment_provider_customers.exists?(id:)
    end

    def payment_provider_error(params)
      type = params[:payment_provider]
      return [:payment_provider, "value_is_mandatory"] if type.blank?
      return [:payment_provider, "value_is_invalid"] if Customer::PAYMENT_PROVIDERS.exclude?(type)

      lookup = PaymentProviders::FindService.call(
        organization_id: organization.id,
        code: params[:payment_provider_code].presence,
        payment_provider_type: type
      )
      [:payment_provider_code, lookup.error.code] unless lookup.success?
    end
  end
end
