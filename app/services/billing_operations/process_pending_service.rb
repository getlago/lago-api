# frozen_string_literal: true

module BillingOperations
  # The clock groups compatible renewals and adjustments into one invoice. On failure,
  # independent renewals can still complete, leaving the adjustment for the next run.
  class ProcessPendingService < BaseProcessService
    MAX_PASSES = 10

    def initialize(customer:, timestamp:, recovery_only: false)
      @recovery_only = recovery_only
      super(customer:, timestamp:)
    end

    def call
      Customers::LockService.call!(customer:, scope: :billing_schedule, transaction: false) do
        next result if customer.reload_organization.billing_paused?

        if recovery_only
          result.invoices = finalize_generating_invoices
          result.has_more_operations = false
          result
        elsif due_units_adjustments?
          # Materialize any renewal that an adjustment depends on before selecting the batch.
          schedule_due_operations(reconcile_units: true)
          super()
        else
          ProcessService.call(customer:, timestamp:)
        end
      end.value
    rescue BaseService::FailedResult => error
      result.fail_with_error!(error)
    end

    private

    attr_reader :recovery_only

    def due_units_adjustments?
      Customer.with_due_billing_operations(timestamp, operations: BillingOperation.units_adjustments).exists?(customer.id)
    end

    def action_types
      BillingOperation::PERIODIC_ACTIONS.keys + ["reconcile_advance_coverage"]
    end

    def process_due_operations
      seen_periodic_cards = Set.new
      attempted_ids = Set.new
      MAX_PASSES.times do
        operations = due_operations.reject do |operation|
          attempted_ids.include?(operation.id) || (!operation.units_adjustment? && seen_periodic_cards.include?(operation.contract_rate_card_id))
        end
        operations.reject!(&:waiting_for_renewal?) if @scheduling_failed
        break if operations.empty?

        operations.concat(same_day_operations(operations, seen_periodic_cards))
        operations.each do |operation|
          attempted_ids << operation.id
          seen_periodic_cards << operation.contract_rate_card_id unless operation.units_adjustment?
        end
        process_invoice_groups(operations)
        pending_changes = due_units_adjustments?
        break unless pending_changes || operations.any?(&:units_adjustment?)

        # The lock and cutoff are unchanged. Only periodic work needs another pass.
        schedule_due_operations(reconcile_units: false) if pending_changes && !@scheduling_failed
      end
    end

    def schedule_due_operations(reconcile_units:)
      scheduling = ScheduleService.call(customer:, timestamp:, reconcile_units:)
      return if scheduling.success?

      @scheduling_failed = true
      @processing_error ||= scheduling.error
    end

    # The next operation on the same card can share the invoice when it belongs
    # to the same local billing day. Never pull a second renewal into this pass.
    def same_day_operations(first_operations, seen_periodic_cards)
      consolidated = first_operations.select { it.contract_rate_card.contract.consolidate_invoice }
      return [] if consolidated.empty?

      by_card = consolidated.index_by(&:contract_rate_card_id)
      last_day = consolidated.map(&:billing_at).max.in_time_zone(customer.applicable_timezone).end_of_day
      following = processable_operations.where(contract_rate_card_id: by_card.keys, billing_at: ..last_day)
        .where.not(id: consolidated.map(&:id)).order(:billing_at, :created_at, :id)
      following.group_by(&:contract_rate_card_id).flat_map do |card_id, candidates|
        first = by_card.fetch(card_id)
        day_end = first.billing_at.in_time_zone(customer.applicable_timezone).end_of_day
        has_periodic = !first.units_adjustment? || seen_periodic_cards.include?(card_id)
        candidates.take_while do |operation|
          # The first operation already loaded the card, contract and product for this group.
          operation.contract_rate_card = first.contract_rate_card
          next false if @scheduling_failed && operation.waiting_for_renewal?(first_in_batch: first)
          next false if !operation.units_adjustment? && has_periodic

          has_periodic ||= !operation.units_adjustment?
          operation.billing_at <= day_end && invoice_kind(operation) == invoice_kind(first)
        end
      end
    end

    def handle_batch_failure(batch, error)
      changes, periodic = batch.partition(&:units_adjustment?)
      return super if changes.empty? || periodic.empty?

      # The mixed transaction rolled back. Retry renewals first. A failed
      # renewal must not release an adjustment that relies on its coverage.
      process_group(periodic)
      failed = periodic.select { it.reload.processed_at.nil? }
      if failed.any?
        blocked = failed.map { [it.contract_rate_card_id, it.target_cycle_started_at] }
        independent = changes.reject { blocked.include?([it.contract_rate_card_id, it.target_cycle_started_at]) }
        process_group(independent) if independent.any?
      else
        @processing_error ||= error
      end
    end
  end
end
