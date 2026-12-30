# frozen_string_literal: true

module PaymentProviderCustomers
  class CreateOrUpdateDefaultService < BaseService
    Result = BaseResult[:payment_provider_customer]

    # params = {
    #   payment_provider
    #   payment_provider_code
    #   provider_customer_id
    #   sync_with_provider
    #   sync
    #   provider_payment_methods
    # }
    def initialize(customer:, params:, new_customer: false, api_version: :v2)
      @customer = customer
      @params = params || {}
      @new_customer = new_customer
      @api_version = api_version

      @old_connection = customer.provider_customer
      @old_payment_provider_type = customer.payment_provider

      @new_payment_provider = find_payment_provider

      super
    end

    def call
      if new_customer? || (v1? && new_connection?)
        upsert_connection
      elsif remove_connection?
        remove_connection
      else
        update_connection
      end

      result.payment_provider_customer = customer.provider_customer
      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    end

    private

    attr_reader :customer, :params, :new_customer, :api_version, :old_connection, :new_payment_provider, :old_payment_provider_type
    alias_method :new_customer?, :new_customer

    def multi_connection?
      customer.organization.feature_flag_enabled?(:multi_connection)
    end

    def new_connection?
      customer.provider_customer&.provider_customer_id.nil? && sync_connetion?
    end

    def remove_connection?
      customer.provider_customer && params.key?(:payment_provider) && params[:payment_provider].nil?
    end

    def upsert_connection?
      type_present = params.key?(:payment_provider) && params[:payment_provider].present?
      code_present = params.key?(:payment_provider_code) && params[:payment_provider_code].present?

      type_present || code_present || sync_connetion? || params[:provider_payment_methods].present?
    end

    def sync_connetion?
      params[:sync_with_provider] || params[:provider_customer_id].present?
    end

    def upsert_connection
      return unless upsert_connection?

      update_customer

      ActiveRecord::Base.transaction do
        customer.payment_provider_customers.update_all(is_default: false, updated_at: Time.current)
        upsert_provider_customer if new_payment_provider
      end
    end

    def find_payment_provider
      PaymentProviders::FindService.call(
        organization_id: customer.organization_id,
        code: params[:payment_provider_code].presence,
        payment_provider_type: params[:payment_provider].presence
      ).payment_provider
    end

    def update_customer
      supported = Customer::PAYMENT_PROVIDERS.include?(params[:payment_provider])

      if params.key?(:payment_provider)
        customer.payment_provider = supported ? params[:payment_provider] : nil
      end

      customer.payment_provider_code =
        if new_payment_provider
          new_payment_provider.code
        elsif supported && params.key?(:payment_provider_code)
          params[:payment_provider_code]
        end

      customer.save!
    end

    def upsert_provider_customer
      connection = PaymentProviders::CreateCustomerFactory.new_instance(
        provider: params[:payment_provider] || old_payment_provider_type,
        customer:,
        payment_provider_id: new_payment_provider.id,
        params:,
        async: !params[:sync]
      ).call!.provider_customer

      customer.reload

      connection.is_default = true
      connection.save!
    end

    def update_connection
      upsert_connection

      UpdateService.call!(customer) if update_connection?
      discard_old_payment_methods if discard_old_payment_methods?
    end

    def update_connection?
      if v1?
        customer.provider_customer&.provider_customer_id.present?
      else
        params[:payment_provider] && params[:provider_customer_id].present? && customer.provider_customer
      end
    end

    def discard_old_payment_methods?
      return false unless v1? || api_context?
      return false if multi_connection? || old_connection.nil?
      return false if customer.provider_customer.nil?

      old_connection.payment_provider_id != new_payment_provider&.id
    end

    def discard_old_payment_methods
      old_connection.payment_methods.find_each do |payment_method|
        PaymentMethods::DestroyService.call(payment_method:)
      end
    end

    def remove_connection
      DestroyService.call!(payment_provider_customer: old_connection)
    end

    def v1?
      api_version == :v1
    end
  end
end
