# frozen_string_literal: true

module Organizations
  class UpdateService < BaseService
    Result = BaseResult[:organization]

    def initialize(organization:, params:, user: nil)
      @organization = organization
      @params = params
      @user = user

      super(nil)
    end

    def call
      ActiveRecord::Base.transaction do
        lock_for_authentication_methods if params.key?(:authentication_methods)
        assign_attributes

        handle_eu_tax_management(params[:eu_tax_management]) if params.key?(:eu_tax_management)

        handle_webhook_url if params.key?(:webhook_url)

        # TODO: only updates the organization grace period,
        #       it does not update related invoices payment due date, etc
        #       this is handled at the billing_entity level.
        #       Remove it when fully migrated to billing_entity.
        if License.premium? && billing.key?(:invoice_grace_period)
          organization.invoice_grace_period = billing[:invoice_grace_period]
        end

        assign_premium_attributes
        handle_base64_logo if params.key?(:logo)

        organization.save!
        update_billing_entity_result =
          BillingEntities::UpdateService.call(billing_entity: organization.default_billing_entity, params: params)
        update_billing_entity_result.raise_if_error!

        if @authentication_methods_diff
          notify_authentication_methods_change
          SyncSandboxSettingsService.call!(organization:,
            enabled_sso_methods: @authentication_methods_diff[:additions])
        end
      end

      ApiKeys::CacheService.expire_all_cache(organization)

      result.organization = organization
      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    end

    private

    attr_reader :organization, :params, :user

    def handle_webhook_url
      webhook_url = params[:webhook_url]
      # Read from the database: `WebhookEndpoint#validate_max_webhook_endpoints` loads the association
      # before an endpoint is inserted, so a loaded one can miss the last endpoint.
      organization.webhook_endpoints.reset
      webhook_endpoint = organization.default_webhook_endpoint

      if webhook_endpoint.nil?
        WebhookEndpoints::CreateService.call!(organization:, params: {webhook_url:})
      elsif webhook_endpoint.webhook_url != webhook_url
        WebhookEndpoints::UpdateService.call!(id: webhook_endpoint.id, organization:, params: {webhook_url:})
      end

      # The endpoint services save their own instances: drop the cached association so responses render the new url.
      organization.webhook_endpoints.reset
    end

    def assign_attributes
      organization.email = params[:email] if params.key?(:email)
      organization.legal_name = params[:legal_name] if params.key?(:legal_name)
      organization.legal_number = params[:legal_number] if params.key?(:legal_number)
      if params.key?(:tax_identification_number)
        organization.tax_identification_number = params[:tax_identification_number]
      end
      organization.address_line1 = params[:address_line1] if params.key?(:address_line1)
      organization.address_line2 = params[:address_line2] if params.key?(:address_line2)
      organization.zipcode = params[:zipcode] if params.key?(:zipcode)
      organization.city = params[:city] if params.key?(:city)
      organization.state = params[:state] if params.key?(:state)
      organization.country = params[:country]&.upcase if params.key?(:country)
      organization.default_currency = params[:default_currency]&.upcase if params.key?(:default_currency)
      organization.document_number_prefix = params[:document_number_prefix] if params.key?(:document_number_prefix)
      organization.slug = params[:slug]&.strip&.downcase if params.key?(:slug)
      organization.finalize_zero_amount_invoice = params[:finalize_zero_amount_invoice] if params.key?(:finalize_zero_amount_invoice)
      organization.net_payment_term = params[:net_payment_term] if params.key?(:net_payment_term)
      organization.document_url_expiration_days = params[:document_url_expiration_days] if params.key?(:document_url_expiration_days)
      organization.document_numbering = params[:document_numbering] if params.key?(:document_numbering)
      if params.key?(:customer_portal_locked_fields)
        organization.customer_portal_locked_fields = params[:customer_portal_locked_fields]&.uniq
      end
      # A reordered resubmission of the same set is no change: assigning it would log and email one.
      if params.key?(:authentication_methods) && requested_authentication_methods.sort != organization.authentication_methods.sort
        deletions = organization.authentication_methods - requested_authentication_methods
        additions = requested_authentication_methods - organization.authentication_methods
        organization.authentication_methods = requested_authentication_methods

        if organization.authentication_methods_changed?
          @authentication_methods_diff = {additions:, deletions:}
        end
      end

      organization.invoice_footer = billing[:invoice_footer] if billing.key?(:invoice_footer)
      organization.document_locale = billing[:document_locale] if billing.key?(:document_locale)
    end

    # Locks the row before anything is assigned (the lock reloads it), so the new methods are compared with the last
    # committed ones, which the SSO integration services also change under this lock. A sandbox has no SSO of its own:
    # an SSO method it adds must be one its production serves, or no login could reach it.
    def lock_for_authentication_methods
      SandboxLockService.call!(organization:, allow_sandbox: true)
      return unless organization.sandbox?

      added = requested_authentication_methods - organization.authentication_methods
      unserved = AuthenticationMethods::PREMIUM_AUTHENTICATION_METHODS -
        organization.production_organization.served_sso_authentication_methods
      return if (added & unserved).empty?

      result.single_validation_failure!(field: :authentication_methods, error_code: "not_served_by_production")
        .raise_if_error!
    end

    # A `null` is an empty list, which the model refuses with a validation error.
    def requested_authentication_methods
      @requested_authentication_methods ||= Array(params[:authentication_methods])
    end

    def billing
      @billing ||= params[:billing_configuration]&.to_h || {}
    end

    def assign_premium_attributes
      return unless License.premium?

      organization.timezone = params[:timezone] if params.key?(:timezone)
      organization.email_settings = params[:email_settings] if params.key?(:email_settings)
    end

    # NOTE: Registered inside the transaction so nothing is sent when the update is rolled back.
    def notify_authentication_methods_change
      additions = @authentication_methods_diff[:additions]
      deletions = @authentication_methods_diff[:deletions]

      after_commit do
        Utils::SecurityLog.produce(
          organization:,
          log_type: "organization",
          log_event: "organization.authentication_methods_updated",
          user:,
          resources: {authentication_methods: {deleted: deletions.presence, added: additions.presence}.compact}
        )

        if user
          OrganizationMailer.with(organization:, user:, additions:, deletions:)
            .authentication_methods_updated.deliver_later
        end
      end
    end

    def handle_base64_logo
      return if params[:logo].blank?

      base64_data = params[:logo].split(",")
      data = base64_data.second
      decoded_base_64_data = Base64.decode64(data)

      # NOTE: data:image/png;base64, should give image/png content_type
      content_type = base64_data.first.split(";").first.split(":").second

      organization.logo.attach(
        io: StringIO.new(decoded_base_64_data),
        filename: "logo",
        content_type:
      )
    end

    def handle_eu_tax_management(eu_tax_management)
      # Note: Actual EU tax management is handled in the billing_entity update service
      organization.eu_tax_management = eu_tax_management

      return unless eu_tax_management

      unless organization.eu_vat_eligible?
        result.single_validation_failure!(error_code: "org_must_be_in_eu", field: :eu_tax_management)
          .raise_if_error!
      end
    end
  end
end
