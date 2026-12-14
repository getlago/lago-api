# frozen_string_literal: true

# Per-company concurrency rule of the QuickBooks integration jobs. sidekiq-throttled calls it with the
# serialized ActiveJob arguments on every fetch and finalize of every provider's job, so it never
# raises and never loads a record: anything it cannot resolve gets no limit.
# It has no organization context: it reads ids by primary key from the job's own global id and
# returns only a number and a digest.
module IntegrationThrottleKey
  QUICKBOOKS_TYPE = "Integrations::QuickbooksIntegration"
  LIMIT = 3
  NO_CONNECTION_SUFFIX = "none"
  CACHE_TTL = 1.hour
  THREAD_KEY = :integration_throttle_key
  RECORD_KEYS = %w[invoice credit_note payment].freeze
  RECORD_CLASSES = %w[Invoice CreditNote Payment].freeze

  # The gem asks for the limit, then for the key suffix, on the thread that later finalizes the job.
  # The suffix reuses the resolution of the limit for the same arguments: a second resolution that
  # fails or changes would count the job under "none", or free a slot in another set than the one it took.
  def self.limit(*args)
    key = company_key(args)
    Thread.current[THREAD_KEY] = [args, key]
    key ? LIMIT : nil
  end

  def self.key_suffix(*args)
    resolved_args, resolved_key = Thread.current[THREAD_KEY]
    key = (resolved_args == args) ? resolved_key : company_key(args)
    key ? Digest::SHA256.hexdigest(key) : NO_CONNECTION_SUFFIX
  end

  # A payload of any other shape (no argument, not a hash, no global id) is expected and resolves to
  # nil in silence. A database or cache error resolves to nil too, with one warning without ids:
  # the gem only logs when this rule raises, so a permanent failure would turn the cap off unseen.
  def self.company_key(args)
    payload = args.first
    return unless payload.is_a?(Hash)

    payload = payload.with_indifferent_access
    from_integration = payload.key?(:integration)
    entry = from_integration ? payload[:integration] : payload.values_at(*RECORD_KEYS).compact.first
    return unless entry.is_a?(Hash) && entry[:_aj_globalid].is_a?(String)

    gid = GlobalID.parse(entry[:_aj_globalid])
    return unless gid

    if from_integration
      cached(gid) { company_key_for(gid.model_id) } if gid.model_name == QUICKBOOKS_TYPE
    elsif RECORD_CLASSES.include?(gid.model_name)
      cached(gid) do
        integration_id = lookup(gid.model_name.constantize, gid.model_id)
        company_key_for(integration_id) if integration_id
      end
    end
  rescue => e
    warn_fail_open(e)
    nil
  end

  # The logger cannot break the never-raise contract.
  def self.warn_fail_open(error)
    Rails.logger.warn("IntegrationThrottleKey fail open: #{error.class}")
  rescue
    nil
  end

  # A nil result is stored too, so a customer without QuickBooks costs one lookup per hour.
  def self.cached(gid, &)
    Rails.cache.fetch("integration_throttle_key/#{gid.model_name}/#{gid.model_id}", expires_in: CACHE_TTL, &)
  end

  # The value Integrations::Aggregator::BaseService#throttle_key counts the QuickBooks rate limit on,
  # so both limits apply to the same company, sandbox and production apart. Without a company id,
  # the integration id stands in, as the connection id does for the rate limit.
  def self.company_key_for(integration_id)
    realm_id, sandbox = Integrations::QuickbooksIntegration.where(id: integration_id)
      .pick(Arel.sql("settings->>'realm_id'"), Arel.sql("settings->>'sandbox'"))
    return integration_id if realm_id.blank?

    "#{(sandbox == "true") ? "quickbooks-sandbox" : "quickbooks"}:#{realm_id}"
  end

  # The record jobs sync to the accounting link of Invoice#accounting_integration_customer. With multi_connection,
  # the invoice's snapshot when it has one, even an empty one, otherwise the customer's default accounting link;
  # without it, the customer's first accounting link. When that link is NetSuite or Xero, or there is none,
  # QuickBooks is not called.
  def self.lookup(klass, id)
    customer_id, invoice_id, organization_id = invoice_reference(klass, id)
    return unless customer_id

    type, integration_id =
      if multi_connection?(organization_id)
        accounting_integration(customer_id, invoice_id)
      else
        first_accounting_integration(customer_id)
      end
    integration_id if type == "IntegrationCustomers::QuickbooksCustomer"
  end

  def self.invoice_reference(klass, id)
    record = klass.unscoped.where(id:)

    case klass.name
    when "Invoice"
      record.pick(:customer_id, :id, :organization_id)
    when "CreditNote"
      record.pick(:customer_id, :invoice_id, :organization_id)
    when "Payment"
      customer_id, payable_type, payable_id, organization_id =
        record.pick(:customer_id, :payable_type, :payable_id, :organization_id)
      [customer_id, payable_invoice_id(payable_type, payable_id), organization_id]
    end
  end

  # A payment request is synced only when all its invoices share one accounting link
  # (PaymentRequest#accounting_integration_customer), so any of its invoices names it.
  def self.payable_invoice_id(payable_type, payable_id)
    case payable_type
    when "Invoice"
      payable_id
    when "PaymentRequest"
      PaymentRequest::AppliedInvoice.where(payment_request_id: payable_id).order(:invoice_id).pick(:invoice_id)
    end
  end

  def self.multi_connection?(organization_id)
    Organization.where(id: organization_id).pick(:feature_flags)&.include?("multi_connection") || false
  end

  def self.accounting_integration(customer_id, invoice_id)
    snapshot = InvoiceConnection.accounting
      .where(invoice_id:)
      .left_joins(:integration_customer)
      .pick("integration_customers.type", "integration_customers.integration_id")

    snapshot || default_accounting_integration(customer_id)
  end

  def self.default_accounting_integration(customer_id)
    IntegrationCustomers::BaseCustomer.accounting
      .where(customer_id:, is_default: true)
      .pick(:type, :integration_id)
  end

  def self.first_accounting_integration(customer_id)
    IntegrationCustomers::BaseCustomer.where(customer_id:).accounting_kind
      .order(:created_at, :id).pick(:type, :integration_id)
  end

  private_class_method :company_key, :warn_fail_open, :cached, :company_key_for, :lookup, :invoice_reference,
    :accounting_integration, :default_accounting_integration, :multi_connection?, :first_accounting_integration, :payable_invoice_id
end
