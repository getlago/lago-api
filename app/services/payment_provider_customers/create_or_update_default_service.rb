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

    attr_reader :customer, :params, :new_customer, :api_version, :old_connection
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
      puts "params = #{params}"

      payment_provider = find_payment_provider
      puts "payment_provider = #{payment_provider&.attributes}"
      puts "old_provider = #{old_connection&.payment_provider&.attributes}"

      update_customer(payment_provider)
      puts "customer = #{customer.payment_provider} - #{customer.payment_provider_code}"

      ActiveRecord::Base.transaction do
        customer.payment_provider_customers.update_all(is_default: false)
        upsert_provider_customer(payment_provider) if payment_provider
        puts "connections = #{customer.reload.payment_provider_customers.map { [it.type, it.code] }}"
      end
    end

    def find_payment_provider
      PaymentProviders::FindService.call(
        organization_id: customer.organization_id,
        code: params[:payment_provider_code].presence,
        payment_provider_type: params[:payment_provider].presence
      ).payment_provider
    end

    def update_customer(payment_provider) 
      supported = Customer::PAYMENT_PROVIDERS.include?(params[:payment_provider])

      payment_provider_type = params[:payment_provider] if supported
      payment_provider_code = if payment_provider
                                payment_provider.code
                              elsif supported && params.key?(:payment_provider_code)
                                params[:payment_provider_code]
                              end

      customer.update!(payment_provider: payment_provider_type, payment_provider_code:)
    end

    def upsert_provider_customer(payment_provider)
      connection = PaymentProviders::CreateCustomerFactory.new_instance(
        provider: params[:payment_provider],
        customer:,
        payment_provider_id: payment_provider.id,
        params: params,
        async: !params[:sync]
      ).call!.provider_customer

      customer.reload

      connection.is_default = true
      connection.save!
      puts "upsert connection: #{connection.attributes}"
    end

    def update_connection
      upsert_connection

      UpdateService.call!(customer) if sync_connection?
      discard_old_payment_methods if discard_old_payment_methods?
    end

    def sync_connection?
      if v1?
        customer.provider_customer&.provider_customer_id.present?
      else
        params[:payment_provider] && params[:provider_customer_id].present? && customer.provider_customer
      end
    end

    def discard_old_payment_methods?
      puts "v1? = #{v1?}"
      puts "api_context? = #{api_context?}"
      puts "multi_connection? = #{multi_connection?}"
      puts "old_connection = #{old_connection&.attributes}"
      puts "current_connection = #{customer.provider_customer&.attributes}"
      puts "change = #{old_connection != customer.provider_customer}"
      return false unless v1? || api_context?
      return false if multi_connection? || old_connection.nil?
      return false if customer.provider_customer.nil?

      old_connection != customer.provider_customer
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
