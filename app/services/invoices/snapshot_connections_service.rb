# frozen_string_literal: true

module Invoices
  # Creates invoice_connections for an invoice based on a connections snapshot.
  # Connections are passed as a hash of { category => connection }, with string or symbol keys.
  # Creates one row per category, storing the connection id, or nil when the category has no connection.
  # The snapshot is taken once, when the invoice is created, and draft refreshes keep it.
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

      InvoiceConnection.insert_all!(invoice_connections) # rubocop:disable Rails/SkipsModelValidations

      result
    end

    private

    attr_reader :invoice, :connections

    def invoice_connections
      InvoiceConnection::CATEGORIES.values.map do |category|
        connection = connections[category]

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
      category == InvoiceConnection::CATEGORIES[:payment]
    end
  end
end
