# frozen_string_literal: true

module Customers
  class CreateService < BaseService
    include Customers::PaymentProviderFinder

    Result = BaseResult[:customer]

    def initialize(**args)
      @organization = args[:organization] || Organization.find_by(id: args[:organization_id])
      @args = args
      super
    end

    activity_loggable(
      action: "customer.created",
      record: -> { result.customer }
    )

    def call
      return result.not_found_failure!(resource: "organization") unless organization

      billing_entity = BillingEntities::ResolveService.call(
        organization:, billing_entity_code: args[:billing_entity_code]
      ).raise_if_error!.billing_entity

      billing_configuration = args[:billing_configuration]&.to_h || {}
      shipping_address = args[:shipping_address]&.to_h || {}

      unless valid_metadata_count?(metadata: args[:metadata])
        return result.single_validation_failure!(
          field: :metadata,
          error_code: "invalid_count"
        )
      end

      integration_customers_validation = IntegrationCustomers::ValidateBatchService.call(integration_customers: args[:integration_customers])
      return result.fail_with_error!(integration_customers_validation.error) unless integration_customers_validation.success?

      unless PaymentTerms::ValidateService.new(result, **args.slice(:payment_term, :net_payment_term)).valid?
        return result
      end

      customer = billing_entity.customers.new(
        organization:,
        external_id: args[:external_id],
        name: args[:name],
        country: args[:country]&.upcase,
        address_line1: args[:address_line1],
        address_line2: args[:address_line2],
        state: args[:state],
        zipcode: args[:zipcode],
        shipping_address_line1: shipping_address[:address_line1],
        shipping_address_line2: shipping_address[:address_line2],
        shipping_country: shipping_address[:country]&.upcase,
        shipping_state: shipping_address[:state],
        shipping_zipcode: shipping_address[:zipcode],
        shipping_city: shipping_address[:city],
        email: args[:email],
        city: args[:city],
        url: args[:url],
        phone: args[:phone],
        logo_url: args[:logo_url],
        legal_name: args[:legal_name],
        legal_number: args[:legal_number],
        external_salesforce_id: args[:external_salesforce_id],
        payment_provider: args[:payment_provider],
        payment_provider_code: args[:payment_provider_code],
        currency: args[:currency],
        document_locale: billing_configuration[:document_locale],
        subscription_invoice_issuing_date_anchor: billing_configuration[:subscription_invoice_issuing_date_anchor],
        subscription_invoice_issuing_date_adjustment: billing_configuration[:subscription_invoice_issuing_date_adjustment],
        tax_identification_number: args[:tax_identification_number],
        firstname: args[:firstname],
        lastname: args[:lastname],
        customer_type: args[:customer_type],
        x402_agent_address: args[:x402_agent_address]
      )

      PaymentTerms::AssignService.call(record: customer, params: args)

      if customer&.organization&.revenue_share_enabled?
        customer.account_type = args[:account_type] if args.key?(:account_type)
        customer.exclude_from_dunning_campaign = customer.partner_account?
      end

      if args.key?(:exclude_from_dunning_campaign)
        customer.exclude_from_dunning_campaign = args[:exclude_from_dunning_campaign]
      end

      if args.key?(:finalize_zero_amount_invoice)
        customer.finalize_zero_amount_invoice = args[:finalize_zero_amount_invoice]
      end

      assign_premium_attributes(customer, args)

      if api_context? && customer.payment_provider.present? && !args.key?(:payment_provider_customers)
        @resolved_payment_provider = required_payment_provider(customer)
        customer.payment_provider_code = resolved_payment_provider.code
      end

      ActiveRecord::Base.transaction do
        customer.save!

        eu_tax_code_result = Customers::EuAutoTaxesService.call(
          customer:,
          new_record: true,
          tax_attributes_changed: true,
          tax_codes: args[:tax_codes]
        )
        args[:tax_codes] = eu_tax_code_result.tax_codes if eu_tax_code_result.success?

        if args[:tax_codes].present?
          taxes_result = Customers::ApplyTaxesService.call(customer:, tax_codes: args[:tax_codes], new_customer: true)
          taxes_result.raise_if_error!
        end

        if args.key?(:skip_invoice_custom_sections) || args.key?(:invoice_custom_section_codes) || args.key?(:configurable_invoice_custom_section_ids)
          Customers::ManageInvoiceCustomSectionsService.call(
            customer:,
            skip_invoice_custom_sections: args[:skip_invoice_custom_sections],
            section_ids: args[:configurable_invoice_custom_section_ids],
            section_codes: args[:invoice_custom_section_codes],
            new_customer: true
          ).raise_if_error!
        end

        args[:metadata].each { |m| create_metadata(customer:, args: m) } if args[:metadata].present?
      end

      # NOTE: the payment_provider_customers array (new shape) takes precedence over the singular
      # provider_customer (deprecated). Only fall back to the legacy path when the array is absent.
      unless args.key?(:payment_provider_customers)
        billing_configuration = args[:provider_customer]&.to_h&.merge(
          payment_provider: args[:payment_provider],
          payment_provider_code: args[:payment_provider_code]
        )
        create_billing_configuration(customer, billing_configuration)
      end

      result.customer = customer

      if args.key?(:payment_provider_customers)
        PaymentProviderCustomers::CreateOrUpdateBatchService.call(
          payment_provider_customers: args[:payment_provider_customers],
          customer:
        ).raise_if_error!
      end

      IntegrationCustomers::CreateOrUpdateBatchService.call(
        integration_customers: args[:integration_customers],
        customer: result.customer,
        new_customer: true
      )

      SendWebhookJob.perform_after_commit("customer.created", customer)
      result
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue ActiveRecord::RecordNotUnique => e
      if e.cause.is_a?(PG::UniqueViolation) &&
          e.cause.result&.error_field(PG::Result::PG_DIAG_CONSTRAINT_NAME) == "index_customers_on_external_id_and_organization_id"
        result.single_validation_failure!(field: :external_id, error_code: "value_already_exist")
      else
        raise
      end
    end

    private

    attr_reader :args, :organization, :resolved_payment_provider

    def valid_metadata_count?(metadata:)
      return true if metadata.blank?
      return true if metadata.count <= ::Metadata::CustomerMetadata::COUNT_PER_CUSTOMER

      false
    end

    def create_metadata(customer:, args:)
      customer.metadata.create!(
        organization:,
        key: args[:key],
        value: args[:value],
        display_in_invoice: args[:display_in_invoice] || false
      )
    end

    def assign_premium_attributes(customer, args)
      return unless License.premium?

      customer.timezone = args[:timezone] if args.key?(:timezone)
      customer.invoice_grace_period = args[:invoice_grace_period] if args.key?(:invoice_grace_period)
    end

    def create_billing_configuration(customer, billing_configuration = {})
      # Without a payment provider there is no provider customer to create, from any source.
      return if billing_configuration.blank? || billing_configuration[:payment_provider].nil?

      create_provider_customer = billing_configuration[:sync_with_provider]
      create_provider_customer ||= billing_configuration[:provider_customer_id]
      return unless create_provider_customer

      create_or_update_provider_customer(customer, billing_configuration)
    end

    def create_or_update_provider_customer(customer, billing_configuration = {})
      PaymentProviders::CreateCustomerFactory.new_instance(
        provider: billing_configuration[:payment_provider] || customer.payment_provider,
        customer:,
        payment_provider_id: (resolved_payment_provider || payment_provider(customer))&.id,
        params: billing_configuration,
        async: !(billing_configuration || {})[:sync]
      ).call.raise_if_error!
    end
  end
end
