# frozen_string_literal: true

# Records on existing invoices the connection of each category (payment, tax, accounting, CRM)
# they were issued under, as Invoices::SnapshotConnectionsService does for new invoices.
# Before multiple connections, a customer has at most one connection per category, so each
# invoice takes its customer's current one, or a row without connection when there is none.
#
# Only inserts rows, in batches of invoices, and never updates existing ones: invoices that already
# have a snapshot are skipped, so the task can be re-run. A customer with several connections in a
# category and no default is ambiguous: its invoices are left without snapshot and reported.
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
      scope.in_batches(of: batch_size) do |batch|
        process_batch(batch)
      end

      result.summary = summary.dup
      result
    end

    private

    attr_reader :organization, :dry_run, :batch_size, :summary

    def scope
      organization.invoices.where.missing(:invoice_connections)
    end

    def process_batch(batch)
      invoices = batch.includes(
        customer: [:payment_provider_customers, :integration_customers]
      ).group_by(&:customer)

      rows = invoices.flat_map do |customer, customer_invoices|
        invoice_connections(customer, customer_invoices)
      end

      InvoiceConnection.insert_all(rows, unique_by: %i[invoice_id category]) if !dry_run && rows.any? # rubocop:disable Rails/SkipsModelValidations
    end

    def invoice_connections(customer, invoices)
      invoices.map(&:id)

      if customer.nil?
        # puts "customer=#{customer_id.inspect} invoices=#{invoices.map(:id).join(",")}} skipped: customer not found"
        summary[:invoices_without_customer] += invoices.size
        return []
      end

      ambiguous = InvoiceConnection::CATEGORIES.values.select { |category| ambiguous?(customer, category) }
      if ambiguous.any?
        summary[:ambiguous_invoices] += invoices.size
        return []
      end

      snapshot = customer.connection_snapshot
      # puts "customer=#{customer.id} invoices=#{invoices.map(:id).join(",")} " +
      # snapshot.map { |category, connection| "#{category}=#{connection&.id || "none"}" }.join(" ")

      invoices.flat_map do |invoice|
        summary[:invoices_snapshotted] += 1

        snapshot.map do |category, connection|
          payment = category == InvoiceConnection::CATEGORIES[:payment]

          {
            invoice_id: invoice.id,
            organization_id: organization.id,
            category:,
            payment_provider_customer_id: (connection&.id if payment),
            integration_customer_id: (connection&.id unless payment)
          }
        end
      end
    end

    def ambiguous?(customer, category)
      connections = customer.connections_for(category)
      connections.many? && connections.none?(&:is_default?)
    end
  end
end
