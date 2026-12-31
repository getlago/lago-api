# frozen_string_literal: true

module Mutations
  module Integrations
    class FetchDraftInvoiceTaxes < BaseMutation
      graphql_name "FetchDraftInvoiceTaxes"

      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "invoices:create"

      description "Fetches taxes for one-off invoice"

      input_object_class Types::Invoices::CreateInvoiceInput

      type Types::Integrations::TaxObjects::FeeObject.collection_type

      def resolve(**args)
        customer = current_organization.customers.find_by(id: args[:customer_id])

        if args[:billing_entity_id].present?
          billing_entity = current_organization.billing_entities.find_by(id: args[:billing_entity_id])
          return not_found_error(resource: "billing_entity") unless billing_entity
        end

        currency = args[:currency] || customer.currency
        return validation_error(messages: {currency: ["value_is_mandatory"]}) if currency.blank?

        result = ::TaxProviders.for_customer(customer).draft(
          invoice: invoice(customer, billing_entity, currency),
          fees: fees(args)
        )

        result.success? ? result.fees : validation_error(messages: {tax_error: [result.error.code]})
      rescue *::Integrations::Aggregator::Taxes::ProviderFailures.errors => error
        failure = ::Integrations::Aggregator::Taxes::ProviderFailures.fail!(
          result: BaseService::Result.new,
          error:,
          provider: customer.tax_customer.integration.provider_key,
          request_limit: :third_party
        )
        result_error(failure)
      end

      private

      # One-off invoices previewed from the UI are not persisted yet, so we build lightweight
      # stand-ins exposing only the subset of the Invoice / Fee interface used by tax reporting.
      # They fail loudly if tax reporting starts reading an attribute we did not anticipate.
      DraftInvoice = Data.define(:issuing_date, :currency, :customer, :billing_entity) do
        def id = nil

        def voided? = false

        def credit_purchase? = false
      end

      DraftFee = Data.define(:add_on_id, :item_id, :invoice_name, :sub_total_excluding_taxes_amount_cents) do
        def id = nil

        def created_at = nil

        def item_key = nil

        def units = nil

        def amount_cents = nil

        def charge? = false

        def product? = false

        def credit_purchase? = false

        def fixed_charge? = false

        def commitment? = false

        def subscription? = false

        def taxable? = !sub_total_excluding_taxes_amount_cents.zero?
      end

      def invoice(customer, billing_entity, currency)
        DraftInvoice.new(
          issuing_date: Time.current.in_time_zone(customer.applicable_timezone).to_date,
          currency:,
          customer:,
          # The invoice is created for the billing entity chosen in the form, the customer's one by default.
          billing_entity: billing_entity || customer.billing_entity
        )
      end

      def fees(args)
        add_ons = current_organization.add_ons.where(id: args[:fees].pluck(:add_on_id)).index_by(&:id)

        args[:fees].map do |fee|
          unit_amount_cents = fee[:unit_amount_cents]
          units = fee[:units]&.to_f || 1

          DraftFee.new(
            add_on_id: fee[:add_on_id],
            item_id: fee[:add_on_id],
            invoice_name: fee[:invoice_display_name].presence || add_ons[fee[:add_on_id]]&.invoice_name,
            sub_total_excluding_taxes_amount_cents: (unit_amount_cents * units).round
          )
        end
      end
    end
  end
end
