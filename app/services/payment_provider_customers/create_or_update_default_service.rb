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
    def initialize(customer:, params:, new_customer: false)
      @customer = customer
      @params = params || {}
      @new_customer = new_customer

      super
    end

    def call
      #puts "new_customer = #{new_customer?}"
      #puts "new_connection = #{new_connection?}"
      #puts "remove_connection = #{remove_connection?}"
      if new_customer?# || new_connection?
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
      puts e.backtrace
      result.fail_with_error!(e)
    end

    private

    attr_reader :customer, :params, :new_customer
    alias new_customer? new_customer

    def multi_connection?
      customer.organization.feature_flag_enabled?(:multi_connection)
    end

    def new_connection?
      customer.provider_customer&.provider_customer_id.nil? &&
        (params[:sync_with_provider] || params[:provider_customer_id].present?)
    end

    def remove_connection?
      customer.provider_customer && params.key?(:payment_provider) && params[:payment_provider].nil?
    end

    def upsert_connection
      return if params[:payment_provider].nil?
      payment_provider = find_payment_provider

      ActiveRecord::Base.transaction do
        customer.payment_provider_customers.update_all(is_default: false)

        connection = upsert_provider_customer(payment_provider)
        connection.is_default = true
        connection.save!

        customer.update!(
          payment_provider: params[:payment_provider],
          payment_provider_code: payment_provider.code
        )
        customer.reload
      end
    end

    def find_payment_provider
      PaymentProviders::FindService.call!(
        organization_id: customer.organization_id,
        code: params[:payment_provider_code].presence,
        payment_provider_type: params[:payment_provider].presence
      ).payment_provider
    end

    def upsert_provider_customer(payment_provider)
      PaymentProviders::CreateCustomerFactory.new_instance(
        provider: params[:payment_provider],
        customer:,
        payment_provider_id: payment_provider.id,
        params: params,
        async: !params[:sync]
      ).call!.provider_customer
    end

    def update_connection
      upsert_connection

      #if params[:provider_customer_id].present?
      if sync_connection?
        PaymentProviderCustomers::UpdateService.call!(customer)
      end
    end

    def sync_connection?
      params[:payment_provider] && params[:provider_customer_id].present?
    end

    def remove_connection
      DestroyService.call!(payment_provider_customer: customer.provider_customer)
    end
  end
end
