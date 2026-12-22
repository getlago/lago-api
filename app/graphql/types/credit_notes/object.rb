# frozen_string_literal: true

module Types
  module CreditNotes
    class Object < Types::BaseObject
      description "CreditNote"
      graphql_name "CreditNote"

      field :id, ID, null: false
      field :number, String, null: false
      field :sequential_id, ID, null: false

      field :issuing_date, GraphQL::Types::ISO8601Date, null: false

      field :description, String, null: true
      field :reason, Types::CreditNotes::ReasonTypeEnum, null: false

      field :credit_status, Types::CreditNotes::CreditStatusTypeEnum, null: true
      field :refund_status, Types::CreditNotes::RefundStatusTypeEnum, null: true

      field :currency, Types::CurrencyEnum, null: false
      field :taxes_rate, Float, null: false

      field :balance_amount_cents, GraphQL::Types::BigInt, null: false
      field :coupons_adjustment_amount_cents, GraphQL::Types::BigInt, null: false
      field :credit_amount_cents, GraphQL::Types::BigInt, null: false
      field :offset_amount_cents, GraphQL::Types::BigInt, null: false
      field :refund_amount_cents, GraphQL::Types::BigInt, null: false
      field :sub_total_excluding_taxes_amount_cents, GraphQL::Types::BigInt, null: false
      field :taxes_amount_cents, GraphQL::Types::BigInt, null: false
      field :total_amount_cents, GraphQL::Types::BigInt, null: false
      field :wallet_credit_before_tax_adjustment_amount_cents, GraphQL::Types::BigInt, resolver_method: :wallet_adjustment_amount_cents, null: false

      field :created_at, GraphQL::Types::ISO8601DateTime, null: false
      field :refunded_at, GraphQL::Types::ISO8601DateTime, null: true
      field :updated_at, GraphQL::Types::ISO8601DateTime, null: false
      field :voided_at, GraphQL::Types::ISO8601DateTime, null: true

      field :file_url, String, null: true
      field :file_url_expires_at, GraphQL::Types::ISO8601DateTime, null: true
      field :xml_url, String, null: true
      field :xml_url_expires_at, GraphQL::Types::ISO8601DateTime, null: true

      field :activity_logs, [Types::ActivityLogs::Object], null: true, permission: "audit_logs:view"
      field :applied_taxes, [Types::CreditNotes::AppliedTaxes::Object]
      field :billing_entity, Types::BillingEntities::Object, null: false
      field :customer, Types::Customers::Object, null: false
      field :invoice, Types::Invoices::Object
      field :items, [Types::CreditNoteItems::Object], null: false

      field :can_be_voided, Boolean, null: false, method: :voidable? do
        description "Check if credit note can be voided"
      end

      field :error_details, [Types::ErrorDetails::Object], null: true
      field :external_integration_id, String, null: true
      field :external_integration_resource_type, Types::CreditNotes::ExternalIntegrationResourceTypeEnum, null: true do
        description "Accounting document that external_integration_id points to: a credit memo, or a QuickBooks refund receipt"
      end
      field :integration_syncable, GraphQL::Types::Boolean, null: false
      field :metadata, [Types::Metadata::Object], null: true
      field :tax_provider_id, String, null: true
      field :tax_provider_syncable, GraphQL::Types::Boolean, null: false

      # NOTE: Document urls read the organization expiry window
      dataload_association_for :organization, :file_url, :file_url_expires_at, :xml_url, :xml_url_expires_at
      dataload_association_for :items, :wallet_adjustment_amount_cents

      def metadata
        object.metadata&.value
      end

      def applied_taxes
        object.applied_taxes.order(tax_rate: :desc)
      end

      # Syncable while a document the credit note should become is not linked yet. A QuickBooks credit note can
      # become a credit memo and a refund receipt, each linked on its own; other providers sync one document.
      def integration_syncable
        return false unless object.should_sync_credit_note?

        linked_types = object.integration_resources
          .joins(:integration)
          .where(integration: {type: ::Integrations::BaseIntegration::INTEGRATION_ACCOUNTING_TYPES})
          .where(syncable_type: "CreditNote")
          .pluck(:resource_type)
        accounting_integration = object.customer.integration_customers.accounting_kind.first&.integration
        expected_types = accounting_integration.is_a?(::Integrations::QuickbooksIntegration) ? object.quickbooks_resource_types : %w[credit_note]

        (expected_types - linked_types).any?
      end

      def tax_provider_syncable
        return false unless object.finalized?
        return false if object.invoice.credit?

        object.error_details.tax_error.any?
      end

      def external_integration_id
        external_integration_resource&.external_id
      end

      def external_integration_resource_type
        external_integration_resource&.resource_type
      end

      def tax_provider_id
        integration_customer = object.customer&.tax_customer
        return nil unless integration_customer

        object.integration_resources.where(integration_id: integration_customer.integration_id).last&.external_id
      end

      private

      # The credit memo, or the QuickBooks refund receipt of a credit note that only refunds.
      def external_integration_resource
        @external_integration_resource ||= begin
          integration_customer = object.customer&.integration_customers&.accounting_kind&.first

          if integration_customer
            resources = IntegrationResource.where(integration: integration_customer.integration, syncable: object)
            resources.find_by(resource_type: :credit_note) || resources.find_by(resource_type: :refund_receipt)
          end
        end
      end
    end
  end
end
