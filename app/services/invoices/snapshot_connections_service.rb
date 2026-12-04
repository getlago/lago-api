# frozen_string_literal: true

module Invoices
  # Records on an invoice the connection it is issued under for each category (payment, tax,
  # accounting, CRM), so later payments, tax retries and syncs keep using it when routing changes.
  # Runs only when the organization has the multi_connection flag.
  #
  # - invoice: the invoice being generated.
  # - connections: {category => connection}
  #   Each one gets a row; a nil connection_id (skipped) is stored as a row with no connection.
  #   When nil, nothing is recorded.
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
