# frozen_string_literal: true

# Records on existing invoices the connection of each category (payment, tax, accounting, CRM)
# they were issued under, as Invoices::SnapshotConnectionsService does for new invoices.
# Runs after BackfillConnectionsService has marked the existing connections as default, so each
# invoice takes its customer's default connections: a row per category with one, none without.
#
# Iterates customers in batches and, for a customer with a connection, inserts the rows of its
# invoices in batches of ids: batch_size sizes both. Only inserts rows, for invoices without any
# snapshot yet, and ignores rows written meanwhile, so the task can be re-run. A customer with several
# connections in a category and no default is ambiguous: its invoices are left without snapshot and reported.
module MultiCustomerConnections
  class BackfillInvoiceConnectionsService < BaseService
    Result = BaseResult[:summary]

    def initialize(organization: nil, dry_run: true, batch_size: 1000)
      @organization = organization
      @dry_run = dry_run
      @batch_size = batch_size
      @summary = Hash.new(0)
      super
    end

    def call
      customers = Customer.with_discarded.where(organization:)
        .includes(:payment_provider_customers, :integration_customers)

      customers.find_each(batch_size:) do |customer|
        process_customer(customer)
      end

      result.summary = summary.dup
      result
    end

    private

    attr_reader :organization, :dry_run, :batch_size, :summary

    def process_customer(customer)
      if InvoiceConnection::CATEGORIES.values.any? { |category| ambiguous?(customer, category) }
        summary[:ambiguous_customers] += 1
        return
      end

      snapshot = base_snapshot(customer)
      return if snapshot.nil?

      count = dry_run ? invoices(customer).count : insert_snapshot(customer, snapshot)
      summary[:invoices_snapshotted] += count if count.positive?
    end

    def invoices(customer)
      Invoice.where(organization_id: organization.id, customer_id: customer.id).where.missing(:invoice_connections)
    end

    # Returns the number of invoices snapshotted.
    def insert_snapshot(customer, snapshot)
      count = 0

      invoices(customer).in_batches(of: batch_size) do |batch|
        inserted = InvoiceConnection.insert_all( # rubocop:disable Rails/SkipsModelValidations
          invoice_connections(batch, snapshot),
          unique_by: %i[invoice_id category],
          returning: %i[invoice_id]
        )

        count += inserted.rows.flatten.uniq.size
      end

      count
    end

    def invoice_connections(invoices, snapshot)
      invoices.pluck(:id).flat_map do |invoice_id|
        snapshot.map { |connection| {invoice_id:, **connection} }
      end
    end

    def base_snapshot(customer)
      snapshot = customer.connection_snapshot
      return if snapshot.empty?

      snapshot.map do |category, connection|
        {
          organization_id: customer.organization_id,
          category:,
          payment_provider_customer_id: (connection.id if payment?(category)),
          integration_customer_id: (connection.id unless payment?(category))
        }
      end
    end

    def payment?(category)
      category == InvoiceConnection::CATEGORIES[:payment]
    end

    def ambiguous?(customer, category)
      connections = customer.connections_for(category)
      connections.many? && connections.none?(&:is_default?)
    end
  end
end
