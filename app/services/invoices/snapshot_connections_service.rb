# frozen_string_literal: true

module Invoices
  # Creates invoice_connections for an invoice based on a connections snapshot.
  # Connections are passed as a hash of { category => connection }, with an entry for each category.
  # Stores the connection id for each category, or nil if no connection is assigned.
  # Runs only when the organization has the multi_connection flag enabled.
  class SnapshotConnectionsService < BaseService
    Result = BaseResult[:invoice]

    def initialize(invoice:, connections:)
      @invoice = invoice
      @connections = connections

      super
    end

    def call
      result.invoice = invoice

      return result unless invoice.organization.feature_flag_enabled?(:multi_connection)
      return result unless connections

      InvoiceConnection.insert_all(invoice_connections) # rubocop:disable Rails/SkipsModelValidations

      result
    end

    private

    attr_reader :invoice, :connections

    def invoice_connections
      connections.map do |category, connection|
        {
          invoice_id: invoice.id,
          organization_id: invoice.organization_id,
          category:,
          payment_provider_customer_id: (connection&.id if payment?(category)),
          integration_customer_id: (connection&.id unless payment?(category))
        }
      end
    end

    def payment?(category)
      category == BillingObjectConnection::CATEGORIES[:payment]
    end
  end
end
