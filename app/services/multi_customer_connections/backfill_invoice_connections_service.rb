# frozen_string_literal: true

# Records on existing invoices the connection of each category (payment, tax, accounting, CRM) they
# were paid or synced through, which can differ from the customer's connection today:
#   * payment: the connection of the succeeded provider payment of a paid invoice, direct or through
#     a payment request, even discarded since;
#   * tax, accounting, CRM: the connection of the integration the invoice was synced to. Integration
#     customers are hard deleted, so the row has no connection when it was deleted since.
# Without such a record, the invoice takes the customer's default connection, the one the app uses for
# it today: a row per category with a default, none without. So does the payment of an unpaid invoice.
#
# Runs after BackfillConnectionsService has marked the existing connections as default.
#
# Iterates customers in batches, and inserts the rows of their invoices in batches: batch_size sizes
# both. Only inserts rows, for invoices without any snapshot yet, and ignores rows written meanwhile,
# so the task can be re-run. A customer with several connections in a category and no default is
# ambiguous: its invoices are left without snapshot and reported.
module MultiCustomerConnections
  class BackfillInvoiceConnectionsService < BaseService
    Result = BaseResult[:summary]

    def initialize(organization:, dry_run: true, batch_size: 1000)
      @organization = organization
      @dry_run = dry_run
      @batch_size = batch_size
      @summary = Hash.new(0)
      super
    end

    def call
      result.summary = summary
      return result unless has_connections?

      customers = Customer.with_discarded.where(organization:)
        .includes(:payment_provider_customers, :integration_customers)

      customers.find_each(batch_size:) do |customer|
        process_customer(customer)
      end

      result
    end

    private

    attr_reader :organization, :dry_run, :batch_size, :summary

    def has_connections?
      PaymentProviderCustomers::BaseCustomer.with_discarded.exists?(organization_id: organization.id) ||
        IntegrationCustomers::BaseCustomer.exists?(organization_id: organization.id) ||
        IntegrationResource.exists?(organization_id: organization.id)
    end

    def process_customer(customer)
      if InvoiceConnection::CATEGORIES.values.any? { |category| ambiguous?(customer, category) }
        summary[:ambiguous_customers] += 1
        return
      end

      invoices(customer).in_batches(of: batch_size) do |batch|
        rows = invoice_connections(customer, batch)
        next if rows.empty?

        invoice_ids = dry_run ? rows.pluck(:invoice_id) : insert_rows(rows)
        count = invoice_ids.uniq.size
        summary[:invoices_snapshotted] += count if count.positive?
      end
    end

    def invoices(customer)
      Invoice.where(organization_id: organization.id, customer_id: customer.id).where.missing(:invoice_connections)
    end

    def insert_rows(rows)
      InvoiceConnection.insert_all( # rubocop:disable Rails/SkipsModelValidations
        rows,
        unique_by: %i[invoice_id category],
        returning: %i[invoice_id]
      ).rows.flatten
    end

    def invoice_connections(customer, batch)
      defaults = customer.connection_snapshot
      invoices = batch.select(:id, :payment_status).to_a

      payment_connection_ids = payment_connection_ids(invoices)
      integration_connection_ids = integration_connection_ids(customer, invoices)

      invoices.flat_map do |invoice|
        InvoiceConnection::CATEGORIES.values.filter_map do |category|
          recorded = payment?(category) ? payment_connection_ids : integration_connection_ids
          key = payment?(category) ? invoice.id : [invoice.id, category]

          if recorded.key?(key)
            row(invoice, category, recorded[key])
          elsif defaults[category]
            row(invoice, category, defaults[category].id)
          end
        end
      end
    end

    # The connection of the latest succeeded provider payment, by invoice id.
    def payment_connection_ids(invoices)
      invoice_ids = invoices.select(&:payment_succeeded?).map(&:id)
      payments = Payment.payment_type_provider.succeeded.where.not(payment_provider_customer_id: nil)

      direct = payments
        .where(payable_type: "Invoice", payable_id: invoice_ids)
        .pluck(:payable_id, :payment_provider_customer_id, :created_at, :id)

      through_payment_request = payments
        .joins("INNER JOIN invoices_payment_requests ON invoices_payment_requests.payment_request_id = payments.payable_id")
        .where(payable_type: "PaymentRequest", invoices_payment_requests: {invoice_id: invoice_ids})
        .pluck("invoices_payment_requests.invoice_id", :payment_provider_customer_id, :created_at, :id)

      (direct + through_payment_request)
        .sort_by { |_invoice_id, _connection_id, created_at, id| [created_at, id] }
        .to_h { |invoice_id, connection_id, *| [invoice_id, connection_id] }
    end

    # The connection to the integration each invoice was synced to, by invoice id and category. An
    # invoice synced to several integrations of a category takes the latest one still connected.
    # The connection is nil when none is.
    def integration_connection_ids(customer, invoices)
      connection_ids = customer.integration_customers.to_h { [it.integration_id, it.id] }
      invoice_ids = invoices.map(&:id)

      IntegrationResource
        .joins(:integration)
        .where(syncable_type: "Invoice", syncable_id: invoice_ids, resource_type: :invoice)
        .order(:created_at, :id)
        .pluck(:syncable_id, :integration_id, "integrations.type")
        .each_with_object({}) do |(invoice_id, integration_id, integration_type), synced|
          category = integration_category(integration_type)
          next if category.nil?

          key = [invoice_id, category]
          synced[key] = connection_ids[integration_id] || synced[key]
        end
    end

    # "Integrations::XeroIntegration" => category of "IntegrationCustomers::XeroCustomer"
    def integration_category(integration_type)
      name = integration_type.demodulize.delete_suffix("Integration")
      IntegrationCustomers::BaseCustomer.category_for("IntegrationCustomers::#{name}Customer")
    end

    def row(invoice, category, connection_id)
      {
        invoice_id: invoice.id,
        organization_id: organization.id,
        category:,
        payment_provider_customer_id: (connection_id if payment?(category)),
        integration_customer_id: (connection_id unless payment?(category))
      }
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
