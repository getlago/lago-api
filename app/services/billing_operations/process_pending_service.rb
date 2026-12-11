# frozen_string_literal: true

module BillingOperations
  # The clock groups compatible renewals and adjustments into one invoice. On failure,
  # independent renewals can still complete, leaving the adjustment for the next run.
  class ProcessPendingService < BaseProcessService
    def call
      Customers::LockService.call!(customer:, scope: :billing_schedule, transaction: false) do
        if due_units_changes?
          # Materialize any renewal that an adjustment depends on before selecting the batch.
          schedule_due_operations
          if @scheduling_failed || processable_operations.where(action_type: BillingOperation::PERIODIC_ACTIONS.keys).exists?
            super()
          else
            ReconcileAdvanceCoverageService.call(customer:, timestamp:)
          end
        else
          ProcessService.call(customer:, timestamp:)
        end
      end.value
    rescue BaseService::FailedResult => error
      result.fail_with_error!(error)
    end

    private

    def due_units_changes?
      Customer.with_due_billing_operations(timestamp, operations: BillingOperation.units_changes).exists?(customer.id)
    end

    def action_types
      BillingOperation::PERIODIC_ACTIONS.keys + ["reconcile_advance_coverage"]
    end

    def process_due_operations
      seen_periodic_cards = Set.new
      attempted_ids = Set.new
      loop do
        operations = due_operations.reject do |operation|
          attempted_ids.include?(operation.id) || (!operation.units_change? && seen_periodic_cards.include?(operation.contract_rate_card_id))
        end
        operations.reject! { |operation| waiting_for_renewal?(operation) } if @scheduling_failed
        break if operations.empty?

        operations.concat(same_day_operations(operations, seen_periodic_cards))
        operations.each do |operation|
          attempted_ids << operation.id
          seen_periodic_cards << operation.contract_rate_card_id unless operation.units_change?
        end
        process_invoice_groups(operations)
        pending_changes = due_units_changes?
        break unless pending_changes || operations.any?(&:units_change?)

        schedule_due_operations if pending_changes && !@scheduling_failed
      end
    end

    def schedule_due_operations
      scheduling = ScheduleService.call(customer:, timestamp:)
      return if scheduling.success?

      @scheduling_failed = true
      @processing_error ||= scheduling.error
    end

    # A failed scheduling pass may have rolled back a renewal due before this change.
    def waiting_for_renewal?(operation, first_in_batch: nil)
      return false unless operation.units_change?
      if first_in_batch&.action_type == "renew_fixed_advance"
        return false if (first_in_batch.coverage_started_at...first_in_batch.coverage_ended_at).cover?(operation.billing_at)
      end

      card = operation.contract_rate_card
      card.needs_reconciliation? && card.next_billing_at && card.next_billing_at <= operation.billing_at
    end

    # The next operation on the same card can share the invoice when it belongs
    # to the same local billing day. Never pull a second renewal into this pass.
    def same_day_operations(first_operations, seen_periodic_cards)
      consolidated = first_operations.select { it.contract_rate_card.contract.consolidate_invoice }
      return [] if consolidated.empty?

      by_card = consolidated.index_by(&:contract_rate_card_id)
      last_day = consolidated.map(&:billing_at).max.in_time_zone(customer.applicable_timezone).end_of_day
      following = processable_operations.where(contract_rate_card_id: by_card.keys, billing_at: ..last_day)
        .where.not(id: consolidated.map(&:id)).includes(contract_rate_card: :contract).order(:billing_at, :created_at, :id)
      following.group_by(&:contract_rate_card_id).flat_map do |card_id, candidates|
        first = by_card.fetch(card_id)
        day_end = first.billing_at.in_time_zone(customer.applicable_timezone).end_of_day
        has_periodic = !first.units_change? || seen_periodic_cards.include?(card_id)
        candidates.take_while do |operation|
          next false if @scheduling_failed && waiting_for_renewal?(operation, first_in_batch: first)
          next false if !operation.units_change? && has_periodic

          has_periodic ||= !operation.units_change?
          operation.billing_at <= day_end && invoice_kind(operation) == invoice_kind(first)
        end
      end
    end

    def handle_batch_failure(batch, error)
      changes, periodic = batch.partition(&:units_change?)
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
