# frozen_string_literal: true

module Customers
  class UpdateService < BaseService
    extend Forwardable
    include Customers::PaymentProviderFinder

    Result = BaseResult[:customer]

    def initialize(customer:, args:)
      @customer = customer
      @args = args

      super
    end

    activity_loggable(
      action: "customer.updated",
      record: -> { customer }
    )

    def call
      return result.not_found_failure!(resource: "customer") unless customer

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

      old_payment_provider = customer.payment_provider
      old_provider_customer = customer.provider_customer
      old_payment_provider_id = resolved_payment_provider_id(customer) if api_context? && old_provider_customer
      original_tax_values = customer.slice(:tax_identification_number, :zipcode, :country).symbolize_keys
      original_searchable_values = customer.slice(*Customer::SEARCHABLE_CUSTOMER_FIELDS)
      ActiveRecord::Base.transaction do
        billing_configuration = args[:billing_configuration]&.to_h || {}
        shipping_address = args[:shipping_address]&.to_h || {}

        if args.key?(:currency)
          Customers::UpdateCurrencyService
            .call(customer:, currency: args[:currency], customer_update: true)
            .raise_if_error!
        end

        customer.name = args[:name] if args.key?(:name)
        customer.tax_identification_number = args[:tax_identification_number] if args.key?(:tax_identification_number)
        customer.country = args[:country]&.upcase if args.key?(:country)
        customer.address_line1 = args[:address_line1] if args.key?(:address_line1)
        customer.address_line2 = args[:address_line2] if args.key?(:address_line2)
        customer.state = args[:state] if args.key?(:state)
        customer.zipcode = args[:zipcode] if args.key?(:zipcode)
        customer.email = args[:email] if args.key?(:email)
        customer.city = args[:city] if args.key?(:city)
        customer.url = args[:url] if args.key?(:url)
        customer.phone = args[:phone] if args.key?(:phone)
        customer.logo_url = args[:logo_url] if args.key?(:logo_url)
        customer.legal_name = args[:legal_name] if args.key?(:legal_name)
        customer.legal_number = args[:legal_number] if args.key?(:legal_number)
        customer.external_salesforce_id = args[:external_salesforce_id] if args.key?(:external_salesforce_id)
        customer.shipping_address_line1 = shipping_address[:address_line1] if shipping_address.key?(:address_line1)
        customer.shipping_address_line2 = shipping_address[:address_line2] if shipping_address.key?(:address_line2)
        customer.shipping_city = shipping_address[:city] if shipping_address.key?(:city)
        customer.shipping_zipcode = shipping_address[:zipcode] if shipping_address.key?(:zipcode)
        customer.shipping_state = shipping_address[:state] if shipping_address.key?(:state)
        customer.shipping_country = shipping_address[:country]&.upcase if shipping_address.key?(:country)
        customer.firstname = args[:firstname] if args.key?(:firstname)
        customer.lastname = args[:lastname] if args.key?(:lastname)
        customer.customer_type = args[:customer_type] if args.key?(:customer_type)

        if args.key?(:finalize_zero_amount_invoice)
          customer.finalize_zero_amount_invoice = args[:finalize_zero_amount_invoice]
        end

        assign_premium_attributes(customer, args)

        customer.payment_provider = args[:payment_provider] if args.key?(:payment_provider)
        customer.payment_provider_code = args[:payment_provider_code] if args.key?(:payment_provider_code)

        if api_context? && customer.payment_provider.present? && !args.key?(:payment_provider_customers) &&
            %i[payment_provider payment_provider_code provider_customer].any? { |key| args.key?(key) }
          customer.payment_provider_code = required_payment_provider(customer).code
        end

        customer.invoice_footer = args[:invoice_footer] if args.key?(:invoice_footer)

        if billing_configuration.key?(:document_locale)
          customer.document_locale = billing_configuration[:document_locale]
        end

        @address_changed = customer.address_changed?

        if args.key?(:billing_configuration)
          billing = args[:billing_configuration]
          customer.invoice_footer = billing[:invoice_footer] if billing.key?(:invoice_footer)
        end

        Customers::UpdateInvoiceIssuingDateSettingsService.call(customer:, params: args)

        # NOTE: A term change never rewrites open drafts (snapshot-freeze):
        #       it applies to future drafts only.
        PaymentTerms::AssignService.call(record: customer, params: args)

        # NOTE: Some fields are not editable if customer is attached to subscriptions:
        #       external_id, account_type
        billing_entity_changed = false
        if args.key?(:billing_entity_code)
          customer.billing_entity = billing_entity
          billing_entity_changed = customer.billing_entity_id_changed?
        end

        if customer.editable?
          customer.external_id = args[:external_id] if args.key?(:external_id)

          if organization.revenue_share_enabled?
            customer.account_type = args[:account_type] if args.key?(:account_type)
          end
        end

        if organization.auto_dunning_enabled?
          if args.key?(:applied_dunning_campaign_id)
            customer.applied_dunning_campaign = applied_dunning_campaign
            customer.exclude_from_dunning_campaign = false
          end

          # NOTE: exclude_from_dunning_campaign has higher priority than applied campaign
          if args.key?(:exclude_from_dunning_campaign)
            customer.exclude_from_dunning_campaign = args[:exclude_from_dunning_campaign]
            customer.applied_dunning_campaign = nil if args[:exclude_from_dunning_campaign]
          end
        end

        # NOTE: partner accounts are excluded from dunning campaigns
        if customer.partner_account?
          customer.exclude_from_dunning_campaign = true
          customer.applied_dunning_campaign = nil
        end

        if old_provider_customer && payment_provider_removed?
          customer.payment_provider_code = nil

          # With multi_connection, removing the provider only drops the default: the connection stays.
          unless multi_connection?
            old_provider_customer.discard!
            old_provider_customer.payment_methods.find_each do |payment_method|
              PaymentMethods::DestroyService.call(payment_method:)
            end
          end
        end

        if customer.applied_dunning_campaign_id_changed? || customer.exclude_from_dunning_campaign_changed?
          customer.reset_dunning_campaign!
        end

        Customers::ManageInvoiceCustomSectionsService.call(
          customer:,
          skip_invoice_custom_sections: args[:skip_invoice_custom_sections],
          section_ids: args[:configurable_invoice_custom_section_ids],
          section_codes: args[:invoice_custom_section_codes]
        ).raise_if_error!

        customer.save!
        customer.error_details.tax_error.delete_all if @address_changed
        customer.reload

        if customer.slice(*Customer::SEARCHABLE_CUSTOMER_FIELDS) != original_searchable_values
          Customers::RefreshInvoicesSearchTermsJob.perform_after_commit(customer.id)
        end

        tax_attributes_changed = original_tax_values.any? { |key, value| args.key?(key) && args[key] != value }

        eu_tax_code_result = Customers::EuAutoTaxesService.call(
          customer:,
          new_record: false,
          tax_attributes_changed: tax_attributes_changed || billing_entity_changed,
          tax_codes: args[:tax_codes]
        )
        args[:tax_codes] = eu_tax_code_result.tax_codes if eu_tax_code_result.success?

        # NOTE: EU-managed taxes (lago_eu_*) belong to the previous billing entity. When the
        #       billing entity changes and no new EU tax applies (new entity does not manage
        #       EU taxes, or a VIES check is still pending), reset them so the customer falls
        #       back to the new billing entity's taxes.
        if billing_entity_changed && args[:tax_codes].nil?
          args[:tax_codes] = customer.taxes.where.not("code ILIKE ?", "lago_eu%").pluck(:code)
        end

        if args[:tax_codes]
          taxes_result = Customers::ApplyTaxesService.call(customer:, tax_codes: args[:tax_codes])
          taxes_result.raise_if_error!
        end
        Customers::Metadata::UpdateService.call(customer:, params: args[:metadata]).raise_if_error! if args[:metadata]
      end

      # NOTE: the payment_provider_customers array (new shape) takes precedence over the singular
      # provider_customer (deprecated). Only fall back to the legacy path when the array is absent.
      if args.key?(:payment_provider_customers)
        PaymentProviderCustomers::CreateOrUpdateBatchService.call(
          payment_provider_customers: args[:payment_provider_customers],
          customer:
        ).raise_if_error!
      else
        if args.key?(:provider_customer) || args.key?(:payment_provider)
          payment_provider = customer.payment_provider || old_payment_provider
          create_or_update_provider_customer(customer, payment_provider, args[:provider_customer])
        end

        # Without a payment provider there is no provider customer to update, as on create.
        if args.dig(:provider_customer, :provider_customer_id) && customer.provider_customer
          update_result = PaymentProviderCustomers::UpdateService.call(customer)
          update_result.raise_if_error!
        end

        # Match v1 REST cleanup without changing GraphQL provider switches: payment methods belong
        # to one provider account, so they go when the provider or its account changes.
        # With multi_connection, the old connection stays and keeps its payment methods.
        if api_context? && old_provider_customer && customer.payment_provider.present? && !multi_connection?
          new_payment_provider_id = resolved_payment_provider_id(customer)
          account_changed = old_payment_provider_id.present? && new_payment_provider_id.present? &&
            old_payment_provider_id != new_payment_provider_id

          if old_payment_provider != customer.payment_provider || account_changed
            old_provider_customer.payment_methods.find_each do |payment_method|
              PaymentMethods::DestroyService.call!(payment_method:)
            end
          end
        end

        if %i[payment_provider payment_provider_code provider_customer].any? { |key| args.key?(key) }
          PaymentProviderCustomers::SyncDefaultFromCustomerService.call!(customer:)
        end
      end

      result.customer = customer

      IntegrationCustomers::CreateOrUpdateBatchService.call(
        integration_customers: args[:integration_customers],
        customer: result.customer,
        new_customer: false
      )
      SendWebhookJob.perform_later("customer.updated", customer)
      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue ActiveRecord::RecordNotFound => e
      result.not_found_failure!(resource: e.model.underscore)
    rescue ActiveRecord::RecordNotUnique => e
      if e.cause.is_a?(PG::UniqueViolation) &&
          e.cause.result&.error_field(PG::Result::PG_DIAG_CONSTRAINT_NAME) == "index_customers_on_external_id_and_organization_id"
        result.single_validation_failure!(field: :external_id, error_code: "value_already_exist")
      else
        raise
      end
    rescue BaseService::FailedResult => e
      e.result
    end

    private

    attr_reader :customer, :args
    def_delegators :customer, :organization

    def billing_entity
      @billing_entity ||= organization.billing_entities.find_by!(code: args[:billing_entity_code])
    end

    def multi_connection?
      organization.feature_flag_enabled?(:multi_connection)
    end

    def payment_provider_removed?
      args.key?(:payment_provider) && args[:payment_provider].nil?
    end

    def valid_metadata_count?(metadata:)
      return true if metadata.blank?
      return true if metadata.count <= ::Metadata::CustomerMetadata::COUNT_PER_CUSTOMER

      false
    end

    def assign_premium_attributes(customer, args)
      return unless License.premium?

      customer.timezone = args[:timezone] if args.key?(:timezone)
    end

    def create_or_update_provider_customer(customer, payment_provider, billing_configuration = {})
      return if payment_provider.nil?

      handle_provider_customer = customer.payment_provider.present?
      handle_provider_customer ||= (billing_configuration || {})[:provider_customer_id].present?
      handle_provider_customer ||= customer.send(:"#{payment_provider}_customer")&.provider_customer_id.present?
      return unless handle_provider_customer

      PaymentProviders::CreateCustomerFactory.new_instance(
        provider: payment_provider,
        customer:,
        payment_provider_id: payment_provider(customer)&.id,
        params: billing_configuration,
        async: !(billing_configuration || {})[:sync]
      ).call.raise_if_error!

      # NOTE: Create service is modifying an other instance of the provider customer
      customer.reload
    end

    # Nil when the code cannot be resolved, so that an ambiguous legacy setup never fails the update.
    def resolved_payment_provider_id(customer)
      PaymentProviders::FindService.call(
        organization_id: customer.organization_id,
        code: customer.payment_provider_code,
        payment_provider_type: customer.payment_provider
      ).payment_provider&.id
    end

    def applied_dunning_campaign
      return customer.applied_dunning_campaign unless args.key?(:applied_dunning_campaign_id)
      return unless args[:applied_dunning_campaign_id]

      organization.dunning_campaigns.find(args[:applied_dunning_campaign_id])
    end
  end
end
