# frozen_string_literal: true

module ContractRateCards
  class ChangeUnitsService < BaseService
    Result = BaseResult[:contract_rate_card]
    APPLICATION_TIMINGS = %w[now next_billing_cycle].freeze

    def initialize(contract_rate_card:, params:)
      @contract_rate_card = contract_rate_card
      @params = params.to_h.with_indifferent_access
      super
    end

    def call
      validate_request
      return result if result.failure?

      Customers::LockService.call!(customer: contract_rate_card.contract.customer, scope: :billing_schedule) do
        lock_contract_and_card
        validate_card
        apply_units_change if result.success?
      end

      result.contract_rate_card = contract_rate_card if result.success?
      result
    rescue ActiveRecord::RecordInvalid => error
      result.record_validation_failure!(record: error.record)
    rescue ActiveRecord::RecordNotUnique => error
      unique_index_failure!(error,
        "index_units_reconciliation_history" => :units,
        "index_current_contract_rate_card_terms" => :units)
    rescue BaseService::FailedResult => error
      result.fail_with_error!(error.result.error)
    rescue BaseLockService::FailedToAcquireLock => error
      result.lock_acquisition_failure!(message: error.message, error:)
    end

    private

    attr_reader :contract_rate_card, :params, :timestamp

    def validate_request
      if !APPLICATION_TIMINGS.include?(params[:apply_units])
        result.single_validation_failure!(field: :apply_units, error_code: "value_is_invalid")
      elsif params.keys.any? { !it.in?(%w[units apply_units]) }
        result.single_validation_failure!(field: :contract, error_code: "contract_locked")
      elsif params[:units].nil?
        result.single_validation_failure!(field: :units, error_code: "value_is_mandatory")
      end
    end

    def lock_contract_and_card
      contract_rate_card.contract.lock!
      contract_rate_card.lock!
    end

    def validate_card
      if !contract_rate_card.contract.active?
        result.single_validation_failure!(field: :contract, error_code: "contract_locked")
      elsif !contract_rate_card.product.fixed?
        result.single_validation_failure!(field: :units, error_code: "value_is_invalid")
      end
    end

    def apply_units_change
      @timestamp = Time.current.floor(6)
      schedule = Billing::RateCards::BuildScheduleService.call!(contract_rate_card:).schedule
      obligation = schedule.obligation_at(timestamp)
      reconcile_current_cycle(schedule, obligation.cycle.started_at) if obligation && contract_rate_card.needs_reconciliation?

      if params[:apply_units] == "now"
        record_units_change(schedule, obligation)
      else
        schedule_units_change(schedule)
      end
      return result if result.failure?

      contract_rate_card.touch # rubocop:disable Rails/SkipsModelValidations
      SendWebhookJob.perform_after_commit("contract_rate_card.updated", contract_rate_card)
    end

    # Only changes in this cycle can affect prepaid units. The clock retries older ones.
    def reconcile_current_cycle(schedule, from)
      contract_rate_card.terms.each do |term|
        next unless term.reconcile_at

        BillingOperations::ReconcileScheduledUnitsService.call!(term:, schedule:, from:, timestamp: BillingSegment.inclusive_end(timestamp))
      end
    end

    def record_units_change(schedule, obligation)
      existing = contract_rate_card.units_changes.find_by(billing_at: timestamp)
      if existing
        code = existing.processed_at ? "units_already_billed" : "value_already_exist"
        return result.single_validation_failure!(field: :units, error_code: code)
      end

      return result.single_validation_failure!(field: :units, error_code: "no_effective_rate") unless obligation

      planned_operation = BillingOperations::Schedule::PlannedOperation.from_obligation(obligation.adjustment_from(timestamp))
      ApplicationRecord.transaction(requires_new: true) do
        schedule_due_renewals(schedule) if contract_rate_card.needs_reconciliation?
        BillingOperations::CreateService.call!(contract_rate_card:, action_type: "reconcile_advance_coverage",
          reason: "contract_units_change", planned_operation:, units: params[:units])
      end
      contract_rate_card.units_changes.reset
    end

    # Save the renewal first, even if the clock has not reached this card yet.
    def schedule_due_renewals(schedule)
      previous = BillingOperation.latest_periodic_by_card([contract_rate_card],
        organization_id: contract_rate_card.organization_id, through: timestamp)
      BillingOperations::Schedule::DueOperationsService.call!(contract_rate_card:, schedule:, timestamp:,
        previous_operation: previous[contract_rate_card.id])
    end

    def schedule_units_change(schedule)
      effective_date = timestamp.in_time_zone(contract_rate_card.applicable_billing_timezone).to_date
      boundary = schedule.next_segment_start(after_date: effective_date)
      return result.single_validation_failure!(field: :contract, error_code: "contract_locked") unless boundary

      history = ContractRateCards::UnitsHistory.for(contract_rate_card, from: timestamp)
      term = contract_rate_card.terms.build(organization: contract_rate_card.organization, units: params[:units],
        effective_date:, application_timing: :next_billing_cycle, reconcile_at: contract_rate_card.needs_reconciliation? ? boundary : nil)
      term.save!
      history.pending_terms_at(timestamp).each(&:destroy!)
      contract_rate_card.terms.reset
    end
  end
end
