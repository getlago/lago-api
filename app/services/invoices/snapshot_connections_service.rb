# frozen_string_literal: true

module Invoices
  # Creates invoice_connections for an invoice based on a connections snapshot.
  # Connections are passed as a hash of { category => connection }, with string or symbol keys,
  # as built by Customer#connection_snapshot and ConnectionResolvable#connection_snapshot.
  # Creates one row per category that has a connection: a missing category or a nil connection
  # means the invoice has no connection for that category, and gets no row.
  # The snapshot is taken once, when the invoice is created, and draft refreshes keep it.
  # Runs only when the organization has the multi_connection flag enabled.
  class SnapshotConnectionsService < BaseService
    Result = BaseResult[:invoice]

    def initialize(invoice:, connections:)
      @invoice = invoice
      @connections = connections&.to_h&.stringify_keys&.compact

      super
    end

    def call
      result.invoice = invoice

      return result unless invoice.organization.feature_flag_enabled?(:multi_connection)
      return result if connections.blank?

      unless valid_connections?
        return result.single_validation_failure!(field: :connections, error_code: "value_is_invalid")
      end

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
          payment_provider_customer_id: (connection.id if payment?(category)),
          integration_customer_id: (connection.id unless payment?(category))
        }
      end
    end

    def valid_connections?
      connections.all? { |category, connection| valid_connection?(category, connection) }
    end

    # The connection must be of the category's kind and belong to the invoice's customer.
    def valid_connection?(category, connection)
      return false unless InvoiceConnection::CATEGORIES.value?(category)

      matches_category = if payment?(category)
        connection.is_a?(PaymentProviderCustomers::BaseCustomer)
      else
        connection.is_a?(IntegrationCustomers::BaseCustomer) && connection.category == category
      end

      matches_category && connection.customer_id == invoice.customer_id
    end

    def payment?(category)
      category == InvoiceConnection::CATEGORIES[:payment]
    end
  end
end
