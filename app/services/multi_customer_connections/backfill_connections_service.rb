# frozen_string_literal: true

# One-time, idempotent backfill for the multi-connection groundwork.
#
# For a single organization it:
#   * sets `code` on payment_provider_customers   (from payment_provider.code)   where code IS NULL
#   * sets `code` on integration_customers        (from integration.code)        where code IS NULL
#   * sets `category` on integration_customers    (derived from the STI type)    where category IS NULL
#   * marks one connection of each (customer, category) `is_default = true`
#
# The category of an integration connection is derived from its STI type, never read from the
# column, which existing rows leave empty.
#
# The default is the connection the app uses before multiple connections:
#   * the only connection of its category;
#   * for payment, the connection of the customer's `payment_provider` (Customer#provider_customer);
#   * for accounting, the first one by id (`accounting_kind.first`).
# Any other group with several connections (CRM, payment without a matching provider) is counted
# as a conflict and left for the customer to choose.
#
# Idempotent: codes/categories only touch NULL rows; defaults only apply when the
# (customer, category) group has no default yet. Re-running is a no-op once complete.
module MultiCustomerConnections
  class BackfillConnectionsService < BaseService
    Result = BaseResult[:summary]

    def initialize(organization:, dry_run: true, batch_size: 1000)
      @organization = organization
      @dry_run = dry_run
      @batch_size = batch_size
      @summary = Hash.new(0)
      super
    end

    def call
      backfill_payment_codes
      backfill_integration_codes_and_categories
      backfill_payment_defaults
      backfill_integration_defaults

      result.summary = summary.dup
      result
    end

    private

    attr_reader :organization, :dry_run, :batch_size, :summary

    def backfill_payment_codes
      scope = PaymentProviderCustomers::BaseCustomer
        .where(organization_id: organization.id, code: nil)
        .where.not(payment_provider_id: nil)
        .includes(:payment_provider)

      scope.find_each(batch_size:) do |pp_customer|
        code = pp_customer.payment_provider&.code
        next if code.blank?

        summary[:payment_codes_set] += 1
        pp_customer.update_columns(code:) unless dry_run # rubocop:disable Rails/SkipsModelValidations
      end
    end

    def backfill_integration_codes_and_categories
      base = IntegrationCustomers::BaseCustomer.where(organization_id: organization.id)
      scope = base.where(code: nil).or(base.where(category: nil)).includes(:integration)

      scope.find_each(batch_size:) do |int_customer|
        updates = {}
        updates[:code] = int_customer.integration&.code if int_customer.code.nil?
        updates[:category] = IntegrationCustomers::BaseCustomer.category_for(int_customer.type) if int_customer.category.nil?
        updates.delete(:code) if updates[:code].blank?
        updates.delete(:category) if updates[:category].blank?
        next if updates.empty?

        summary[:integration_codes_set] += 1 if updates.key?(:code)
        summary[:integration_categories_set] += 1 if updates.key?(:category)
        int_customer.update_columns(updates) unless dry_run # rubocop:disable Rails/SkipsModelValidations
      end
    end

    def backfill_payment_defaults
      customer_ids = PaymentProviderCustomers::BaseCustomer
          .where(organization_id: organization.id)
          .select("distinct on (customer_id) customer_id")

      customers = Customer.with_discarded.where(organization:).where(id: customer_ids)

      customers.in_batches(of: batch_size) do |batch|
        customers_by_id = batch.index_by(&:id)

        scope = PaymentProviderCustomers::BaseCustomer
          .where(organization_id: organization.id, customer_id: customers_by_id.keys)
          .select(:id, :customer_id, :type, :code, :is_default, :payment_provider_id)
          .includes(:payment_provider)
          .group_by(&:customer_id)

        scope.each do |customer_id, connections|
          next if connections.any?(&:is_default?)

          connection = default_payment_connection(customers_by_id[customer_id], connections)
          mark_as_default(connection, :payment)
        end
      end
    end

    def default_payment_connection(customer, connections)
      type = customer.payment_provider
      code = customer.payment_provider_code
      return if type.blank? && code.blank?

      connections.find do |connection|
        # To the actual number of confilicts in dry run, we need to check the 
        # code agaings payment_provider code, as connection.code is not set yet
        connection_code = (connection.code || connection.payment_provider&.code)

        (type.blank? || connection.type == "PaymentProviderCustomers::#{type.classify}Customer") &&
          (code.blank? || connection_code == code)
      end
    end

    def backfill_integration_defaults
      customer_ids = IntegrationCustomers::BaseCustomer
        .where(organization_id: organization.id)
        .select("distinct on (customer_id) customer_id")

      customers = Customer.where(organization:).where(id: customer_ids)

      customers.in_batches(of: batch_size) do |batch|
        scope = IntegrationCustomers::BaseCustomer
          .where(organization_id: organization.id, customer_id: batch.select(:id))
          .select(:id, :customer_id, :type, :is_default)
          .order(:customer_id, id: :asc)
          .group_by { [it.customer_id, IntegrationCustomers::BaseCustomer.category_for(it.type)] }

        scope.each do |(_customer_id, category), connections|
          next if category.nil? # unknown STI type, nothing to route
          next if connections.any?(&:is_default?)

          connection = default_integration_connection(connections, category)
          mark_as_default(connection, :integration)
        end
      end
    end

    # Tax - a customer can only have one tax connection, and it's always marked as the default.
    # Accounting - it picks the first connection by id, the same one accounting_kind.first uses in main.
    # CRM - a single connection becomes the default. Several are a conflict, with no default set.
    def default_integration_connection(connections, category)
      return connections.first if connections.one?

      connections.first if category == IntegrationCustomers::BaseCustomer::CATEGORIES[:accounting]
    end

    def mark_as_default(connection, type)
      if connection
        summary[:"#{type}_defaults_set"] += 1
        connection.update_columns(is_default: true) unless dry_run # rubocop:disable Rails/SkipsModelValidations
      else
        summary[:"#{type}_default_conflicts"] += 1
      end
    end
  end
end
