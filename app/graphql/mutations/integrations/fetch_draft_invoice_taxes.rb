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

        result = ::Integrations::Aggregator::Taxes::Invoices::CreateDraftService.call(
          invoice: invoice(customer, args),
          fees: fees(args)
        )

        result.success? ? result.fees : validation_error(messages: {tax_error: [result.error.code]})
      rescue *::Integrations::Aggregator::Taxes::ProviderFailures.errors => error
        failure = ::Integrations::Aggregator::Taxes::ProviderFailures.fail!(
          result: BaseService::Result.new,
          error:,
          provider: customer.tax_customer.integration.provider_key
        )
        third_party_error(failure)
      end

      private

      # One-off invoices previewed from the UI are not persisted yet, so we build lightweight
      # stand-ins exposing only the subset of the Invoice / Fee interface used by tax reporting.
      # They fail loudly if tax reporting starts reading an attribute we did not anticipate.
      DraftInvoice = Data.define(:issuing_date, :currency, :customer) do
        def voided? = false
      end

      DraftFee = Data.define(:add_on_id, :item_id, :sub_total_excluding_taxes_amount_cents) do
        def id = nil

        def created_at = nil

        def item_key = nil

        def units = nil

        def amount_cents = nil

        def charge? = false

        def product? = false

        def fixed_charge? = false

        def commitment? = false

        def subscription? = false

        def taxable? = !sub_total_excluding_taxes_amount_cents.zero?
      end

      # GraphQL has no 429 mapping, so a provider request limit answers as any other provider failure.
      def third_party_error(failure)
        return result_error(failure) unless failure.error.is_a?(BaseService::TooManyProviderRequestsFailure)

        result_error(
          BaseService::Result.new.third_party_failure!(
            third_party: failure.error.provider_name,
            error_code: nil,
            error_message: failure.error.message
          )
        )
      end

      def invoice(customer, args)
        DraftInvoice.new(
          issuing_date: Time.current.in_time_zone(customer.applicable_timezone).to_date,
          currency: args[:currency],
          customer:
        )
      end

      def fees(args)
        args[:fees].map do |fee|
          unit_amount_cents = fee[:unit_amount_cents]
          units = fee[:units]&.to_f || 1

          DraftFee.new(
            add_on_id: fee[:add_on_id],
            item_id: fee[:add_on_id],
            sub_total_excluding_taxes_amount_cents: (unit_amount_cents * units).round
          )
        end
      end
    end
  end
end
