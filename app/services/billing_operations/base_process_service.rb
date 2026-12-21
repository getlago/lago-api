# frozen_string_literal: true

module BillingOperations
  class BaseProcessService < BaseService
    Result = BaseResult[:invoices, :has_more_operations]
    EmptyInvoice = Class.new(StandardError)
    def initialize(customer:, timestamp:)
      @customer = customer
      @timestamp = timestamp
      super
    end

    def call
      result.invoices = []
      result.has_more_operations = false
      @attempted_operations = []
      @made_progress = false
      Customers::LockService.call!(customer:, scope: :billing_schedule, transaction: false) do
        settle_due_grants if customer.organization.catalog_wallets_enabled?
        process_due_operations
        finalized_invoices = finalize_generating_invoices
        delete_terminated_contract_snapshots(attempted_operations, finalized_invoices)
        result.invoices.each(&:reload)
        result.has_more_operations = @made_progress && processable_operations.exists?
      end
      failure = @processing_error || @settle_error
      raise failure if failure

      result
    rescue BaseService::FailedResult => error
      result.fail_with_error!(error)
    end

    private

    attr_reader :customer, :timestamp, :attempted_operations

    def process_due_operations
      process_invoice_groups(due_operations.to_a)
    end

    def process_invoice_groups(operations)
      attempted_operations.concat(operations)
      operations.group_by { [invoice_kind(it), invoice_group_key(it)] }.each_value do |batch|
        process_group(batch)
      end
    end

    def process_group(batch)
      invoice = process_invoice_batch(batch)
      @made_progress ||= batch.any?
      result.invoices << invoice if invoice
    rescue BaseService::FailedResult => error
      handle_batch_failure(batch, error)
    end

    def handle_batch_failure(_batch, error)
      @processing_error ||= error
    end

    def settle_due_grants
      due_catalog_wallets.each do |catalog_wallet|
        settle_result = CatalogWallets::SettleDueGrantsService.call(catalog_wallet:, timestamp:)
        @settle_error ||= settle_result.error if settle_result.failure?
      end
    end

    def due_catalog_wallets
      due_wallet_ids = CatalogWalletCreditAllocation.due_for_grant(timestamp)
        .where(organization_id: customer.organization_id).select(:catalog_wallet_id)

      customer.catalog_wallets.where(organization_id: customer.organization_id, id: due_wallet_ids).order(:id)
    end

    def due_operations
      operations = processable_operations.earliest_per_contract_rate_card

      BillingOperation.from(operations, :billing_operations).where(action_type: action_types)
        .includes(contract_rate_card: {contract: :customer, rate_card: {product: :billable_metric}})
        .order(:billing_at, :contract_rate_card_id, :created_at, :id)
    end

    def processable_operations
      customer_contracts = customer.contracts.where(organization_id: customer.organization_id).eligible_for_billing(timestamp)
      customer.billing_operations.due_for_processing(timestamp)
        .where(organization_id: customer.organization_id)
        .processable
        .joins(:customer, :contract_rate_card).where(customers: {deleted_at: nil, organization_id: customer.organization_id})
        .merge(ContractRateCard.kept.where(organization_id: customer.organization_id, contract_id: customer_contracts.select(:id)))
    end

    def invoice_kind(operation)
      case operation.action_type
      when "regroup_paid_fees"
        :advance_charges
      else
        :contract
      end
    end

    def invoice_group_key(operation)
      return operation.id if operation.late_payment?

      contract = operation.contract_rate_card.contract
      [
        operation.billing_at.in_time_zone(customer.applicable_timezone).to_date,
        contract.consolidate_invoice ? :shared : [operation.contract_rate_card_id, operation.id],
        operation.contract_rate_card.rate_card.currency,
        contract.billing_entity_id || customer.billing_entity_id,
        payment_method_key(contract),
        contract.purchase_order_number,
        connections_key(contract)
      ]
    end

    def payment_method_key(contract)
      if contract.payment_method_id.present?
        [contract.payment_method_id, contract.payment_method_type]
      elsif contract.payment_method_type == "manual"
        [nil, "manual"]
      elsif customer.default_payment_method.present?
        [customer.default_payment_method.id, "provider"]
      else
        [nil, contract.payment_method_type]
      end
    end

    def connections_key(contract)
      return unless customer.organization.feature_flag_enabled?(:multi_connection)

      contract.connection_snapshot.transform_values(&:id)
    end

    def process_invoice_batch(operations)
      batch_operations = operations.dup
      invoice = nil
      ActiveRecord::Base.transaction(requires_new: true) do
        # Same-day adjustments share one card. Lock and preload a single instance per batch.
        locked_cards = {}
        operations.select! do |operation|
          billing_at = operation.billing_at
          operation.reload(lock: true)
          locked_cards[operation.contract_rate_card_id] ||= operation.contract_rate_card.lock!
          operation.contract_rate_card = locked_cards.fetch(operation.contract_rate_card_id)
          next false unless operation.billing_at == billing_at

          operation.due_for_processing?(timestamp:)
        end
        next if operations.empty?

        preload_billing_inputs(operations)
        segments_by_operation = operations.index_with { |operation| resolve_segments(operation) }
        billing_segments = segments_by_operation.values.flatten(1)
        invoice = if billing_segments.any?
          if invoice_kind(operations.first) == :advance_charges
            regroup_paid_fees(operations, billing_segments, segments_by_operation)
          else
            create_contract_invoice(billing_segments, segments_by_operation)
          end
        end
        complete_operations(operations)
      end
      # The run keeps each invoice until it ends, while its fees are only needed by its own batch.
      invoice&.association(:fees)&.reset
      invoice
    ensure
      # The run also keeps its operations, which only need their card id once their batch is done.
      batch_operations.each do |operation|
        operation.association(:segments).reset
        operation.association(:contract_rate_card).reset
      end
    end

    # Locking reloads each operation and its card, which drops what was preloaded with them.
    def preload_billing_inputs(operations)
      ActiveRecord::Associations::Preloader.new(
        records: operations,
        associations: {segments: [], contract_rate_card: [
          :organization,
          :terms,
          {product: [:billable_metric, {filters: {values: :billable_metric_filter}}]},
          {rate_card: [:rates, {product: :billable_metric}]},
          {rate_phases: :rate_override},
          {contract: :customer}
        ]}
      ).call
      share_preloaded_records(operations)
      codes = operations.filter_map { it.contract_rate_card.rate_card.applied_pricing_unit_code }.uniq
      @pricing_units_by_code = codes.any? ? customer.organization.pricing_units.where(code: codes).index_by(&:code) : {}
    end

    # A segment row's rate and override, and a rate card's filter, are already loaded through the card, its phases
    # and its product. Loading them through their own paths too would keep a second copy until the batch commits.
    def share_preloaded_records(operations)
      filters_by_product = {}.compare_by_identity
      unmatched = {rate_card_rate: [], rate_override: [], product_filter: []}
      operations.each do |operation|
        card = operation.contract_rate_card
        rate_card = card.rate_card
        rates = rate_card.rates.index_by(&:id)
        overrides = card.rate_phases.filter_map(&:rate_override).index_by(&:id)
        operation.segments.each do |row|
          share_record(row, :rate_card_rate, rates, unmatched)
          share_record(row, :rate_override, overrides, unmatched) if row.rate_override_id
        end

        next unless rate_card.product_filter_id

        filters = filters_by_product[card.product] ||= card.product.filters.index_by(&:id)
        share_record(rate_card, :product_filter, filters, unmatched)
      end

      # A discarded rate, override or filter is no longer listed by its card, phases or product.
      ActiveRecord::Associations::Preloader.new(records: unmatched[:rate_card_rate], associations: :rate_card_rate).call
      ActiveRecord::Associations::Preloader.new(records: unmatched[:rate_override], associations: :rate_override).call
      ActiveRecord::Associations::Preloader.new(
        records: unmatched[:product_filter], associations: {product_filter: {values: :billable_metric_filter}}
      ).call
    end

    def share_record(owner, name, loaded_by_id, unmatched)
      record = loaded_by_id[owner[owner.association(name).reflection.foreign_key]]
      if record
        owner.association(name).target = record
      else
        unmatched[name] << owner
      end
    end

    # An obsolete terminal renewal bills nothing, but still completes and clears its clock.
    def resolve_segments(operation)
      return [] if obsolete_terminal_renewal?(operation)

      ResolveSegmentsService.call!(operation:, pricing_units_by_code: @pricing_units_by_code).billing_segments
    end

    def obsolete_terminal_renewal?(operation)
      return false unless operation.action_type.in?(BillingOperation::ADVANCE_RENEWALS)

      ended_at = operation.contract_rate_card.contract.billing_ends_at
      ended_at && ended_at <= operation.target_cycle_started_at
    end

    def create_contract_invoice(segments, segments_by_operation)
      contract = segments.first.contract
      operations = segments_by_operation.filter_map { |operation, planned_segments| operation if planned_segments.any? }
      ActiveRecord::Base.transaction(requires_new: true) do
        invoice = Invoices::CreateGeneratingService.call!(
          customer:, billing_entity: contract.billing_entity || customer.billing_entity,
          invoice_type: :contract, currency: segments.first.currency, datetime: timestamp,
          recurring: Invoice.recurring_contract?(operations, at: timestamp, timezone: customer.applicable_timezone),
          purchase_order_number: contract.purchase_order_number,
          connections: contract.connection_snapshot
        ).invoice
        context = customer.applicable_invoice_grace_period(billing_entity: invoice.billing_entity).positive? ? :draft : :finalize
        outputs = BillingOperations::ComputeInvoiceService.call!(
          invoice:, segments_by_operation:, context:
        ).outputs
        raise EmptyInvoice if context == :finalize && !invoice.fees.exists?

        Invoices::ApplyInvoiceCustomSectionsService.call!(
          invoice:, resources: segments.map(&:contract).uniq.map do |resource|
            Invoices::ApplyInvoiceCustomSectionsService::Resource.from(resource:)
          end
        )
        if context == :draft
          invoice.update!(status: :draft)
          notify_draft_created(invoice)
        else
          billed = operations.select do |operation|
            segments_by_operation.fetch(operation).any? { |segment| outputs.fetch(segment).any? }
          end
          restore_processing_date(invoice, billed) if billed.size < operations.size
          operations = billed
          Invoices::FlagContractWalletsForRefreshService.call(invoice:)
        end
        operations.each { |operation| operation.invoice = invoice }
        invoice
      end
    rescue EmptyInvoice
      nil
    end

    # A renewal without fees cannot anchor another operation's immediate invoice.
    def restore_processing_date(invoice, billed_operations)
      issuing_date = invoice.expected_finalization_date
      return if invoice.issuing_date == issuing_date
      return if Invoice.recurring_contract?(billed_operations, at: timestamp, timezone: invoice.timezone)

      invoice.update!(issuing_date:, payment_due_date: invoice.snapshotted_payment_term.due_date_for(issuing_date))
    end

    def regroup_paid_fees(operations, segments, segments_by_operation)
      contract = segments.first.contract
      billing_at = operations.first.billing_at
      invoice = nil
      ActiveRecord::Base.transaction(requires_new: true) do
        items = segments.map { ::Fees::ChargeService::MeteredItem.from_billing_segment(billing_segment: it) }
        contexts = segments.map { Billing::Context.for_contract_rate_card(it.contract_rate_card) }
        if operations.first.late_payment?
          recovery_fees = ::Fees::AdvanceChargesToDatetimeFilterResolver.new(
            billing_contexts: contexts, billing_at:, metered_items: items
          ).late_payment_fees
          billing_entity = recovery_billing_entity(recovery_fees)
          next unless billing_entity
        else
          billing_entity = contract.applicable_billing_entity
        end

        invoice = Invoices::CreateGeneratingService.call!(
          customer:, invoice_type: :advance_charges, currency: segments.first.currency,
          datetime: segments.first.billing_at, skip_charges: true,
          billing_entity:, purchase_order_number: contract.purchase_order_number,
          connections: contract.connection_snapshot
        ).invoice
        fee_result = ::Fees::AdvanceChargesService.call!(
          invoice:, billing_contexts: contexts, metered_items: items, billing_at:, recovery_fees:
        )
        invoiced_segments = fee_result.invoiced_metered_items.map(&:billing_segment)
        raise EmptyInvoice if invoice.fees.reload.empty?

        Invoices::AggregateAmountsAndTaxesFromFees.call!(invoice:)
        Invoices::ApplyInvoiceCustomSectionsService.call!(
          invoice:, resources: segments.map(&:contract).uniq.map do |resource|
            Invoices::ApplyInvoiceCustomSectionsService::Resource.from(resource:)
          end
        )
        invoice.update!(payment_status: :succeeded)
        operations_with_billed_segments(invoiced_segments, segments_by_operation).each { |operation| operation.invoice = invoice }
      end
      invoice
    rescue EmptyInvoice
      nil
    end

    # Simultaneous payments each have a recovery; only take one original issuer per operation.
    def recovery_billing_entity(fees)
      customer.organization.all_billing_entities.where(id: fees.select(:billing_entity_id)).order(:id).first
    end

    # Operations with no billed segments must not inherit another operation's invoice in a consolidated batch.
    def operations_with_billed_segments(billed_segments, segments_by_operation)
      segments_by_operation.filter_map do |operation, segments|
        operation if segments.intersect?(billed_segments)
      end
    end

    # The clock moves to the obligation after this one, in the same transaction as the billing.
    def complete_operations(operations)
      operations.each do |operation|
        # Validating the invoice link reads the customer, which would otherwise load once per operation.
        operation.customer = customer if operation.customer_id == customer.id
        operation.update!(processed_at: timestamp)
        reset_billing_clock(operation) if !operation.late_payment? && BillingOperation::PERIODIC_ACTIONS.key?(operation.action_type)
      end

      # Lifetime alerts wait for these fees while the clock is due: billing them ends the wait
      UsageMonitoring::TrackLifetimeAlertActivitiesService.call!(
        organization: customer.organization,
        contracts: customer.contracts.where(id: operations.map { it.contract_rate_card.contract_id })
      )
    end

    def reset_billing_clock(operation)
      card = operation.contract_rate_card
      if obsolete_terminal_renewal?(operation)
        card.update!(next_billing_at: nil)
      else
        ContractRateCards::ResetBillingClockService.call!(contract_rate_card: card, timestamp:, completed_operation: operation)
      end
    end

    def finalize_generating_invoices
      invoice_ids = customer.billing_operations.completed.where(organization_id: customer.organization_id)
        .joins(:invoice).where(invoices: {status: :generating}).select(:invoice_id)

      invoices = customer.invoices.generating.where(organization_id: customer.organization_id, id: invoice_ids).to_a
      # Number a retried invoice by the date it will carry, not its original projection.
      invoices.sort_by! do |invoice|
        date = invoice.contract? ? invoice.issuing_date_on_finalization : invoice.issuing_date
        [date, invoice.id]
      end
      invoices.each do |invoice|
        if invoice.advance_charges?
          Invoices::FinalizeAndPublishAdvanceChargesService.call!(invoice:)
        elsif invoice.contract?
          Invoices::FinalizeContractInvoiceService.call!(invoice:)
        end
      end
    end

    # A retry finalizes the invoices of operations that an earlier run completed
    def delete_terminated_contract_snapshots(operations, finalized_invoices)
      finalized_card_ids = BillingOperation.where(organization_id: customer.organization_id, invoice_id: finalized_invoices.map(&:id))
        .pluck(:contract_rate_card_id)
      contract_ids = ContractRateCard.with_discarded
        .where(organization_id: customer.organization_id, id: operations.map(&:contract_rate_card_id) + finalized_card_ids)
        .select(:contract_id)

      customer.contracts.terminated.where(organization_id: customer.organization_id, id: contract_ids).find_each do |contract|
        RecurringAggregationSnapshots::DeleteTerminatedContractService.call!(contract:)
      end
    end

    def notify_draft_created(invoice)
      customer.flag_wallets_for_refresh
      Invoices::FlagContractWalletsForRefreshService.call(invoice:)
      SendWebhookJob.perform_after_commit("invoice.drafted", invoice)
      Utils::ActivityLog.produce_after_commit(invoice, "invoice.drafted")
      return if invoice.tax_pending?

      SendWebhookJob.perform_after_commit("invoice.ready_to_finalize", invoice)
      Utils::ActivityLog.produce_after_commit(invoice, "invoice.ready_to_finalize")
    end
  end
end
