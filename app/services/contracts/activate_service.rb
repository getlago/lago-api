# frozen_string_literal: true

module Contracts
  # Starts a pending contract once its start has arrived and schedules its
  # first billing. A pending contract with an active sibling on the same
  # external id is a replacement whose predecessor should have been ended by
  # the handover: activation fails rather than leave it waiting unnoticed.
  class ActivateService < BaseService
    Result = BaseResult[:contract]

    def initialize(contract:, timestamp: Time.current)
      @contract = contract
      @timestamp = timestamp
      super
    end

    def call
      return result.not_found_failure!(resource: "contract") unless contract

      ActiveRecord::Base.transaction do
        Customers::LockService.call!(customer: contract.customer, scope: :billing_schedule) do
          # Re-read under lock: a contract canceled since it was loaded stays canceled.
          contract.lock!
          next unless contract.activation_due?(at: timestamp)

          if active_sibling?
            return result.single_validation_failure!(field: :external_id, error_code: "active_contract_exists")
          end

          # Card and phase edits lock the card, then read the contract: holding the
          # cards makes an edit in flight finish first, and a later one see the activation.
          contract.applied_rate_cards.lock.pluck(:id)

          move_start_past_billed_usage
          contract.update!(status: :active)
          schedule_initial_billing
          grant_credit_allocations if contract.organization.catalog_wallets_enabled?
          SendWebhookJob.perform_after_commit("contract.started", contract)
          Utils::ActivityLog.produce_after_commit(contract, "contract.started")
        end
      end

      result.contract = contract
      result
    rescue ActiveRecord::RecordNotUnique => e
      # An active sibling committed after the check; same answer as the check.
      raise unless e.message.include?("index_contracts_on_live_external_id")

      result.single_validation_failure!(field: :external_id, error_code: "active_contract_exists")
    rescue BaseService::FailedResult => e
      e.result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseLockService::FailedToAcquireLock => e
      result.lock_acquisition_failure!(message: e.message, error: e)
    end

    private

    attr_reader :contract, :timestamp

    # As for subscriptions, a backdated start does not reopen what was already billed under the
    # same external id. The billing cycles keep the day the caller asked for.
    def move_start_past_billed_usage
      first_unbilled_at = [first_unbilled_after_contracts, first_unbilled_after_subscriptions].compact.max
      return if first_unbilled_at.nil? || first_unbilled_at <= contract.started_at.floor(3)

      billing_anchor_date = contract.effective_billing_anchor_date
      contract.started_at = first_unbilled_at
      contract.billing_anchor_date = billing_anchor_date if billing_anchor_date != contract.effective_billing_anchor_date
    end

    # Events are dated to the millisecond. A contract does not bill an event at the instant it ends.
    def first_unbilled_after_contracts
      previous_contracts = contract.organization.contracts.terminated
        .where(external_id: contract.external_id, terminated_at: contract.started_at.floor(3)..).to_a
      return if previous_contracts.empty?

      coverage_ends = billed_coverage_ends(previous_contracts)
      previous_contracts.filter_map { billed_until(it, coverage_ends.fetch(it.id, [])) }.max&.ceil(3)
    end

    # Deleting the final draft invoice leaves its usage unbilled, for the replacing contract to take
    # over from the end of the coverage still billed on the same card.
    def billed_until(previous_contract, coverage_ends)
      ends_at = previous_contract.billing_ends_at
      reopened = coverage_ends.select { |_, last_end, billed_end| last_end >= ends_at && (billed_end.nil? || billed_end < ends_at) }

      reopened.empty? ? ends_at : reopened.filter_map(&:last).max
    end

    # Per card of each contract: the end of its coverage, and of its coverage outside deleted invoices.
    def billed_coverage_ends(previous_contracts)
      deleted = Invoice.statuses.fetch("deleted")

      BillingOperation.joins(:contract_rate_card).left_joins(:invoice)
        .where(organization_id: contract.organization_id, cancelled_at: nil, contract_rate_cards: {contract_id: previous_contracts.map(&:id)})
        .group("contract_rate_cards.contract_id", :contract_rate_card_id)
        .pluck(
          "contract_rate_cards.contract_id",
          Arel.sql("MAX(billing_operations.coverage_ended_at) AS last_end"),
          Arel.sql("MAX(billing_operations.coverage_ended_at) FILTER (WHERE invoices.status IS DISTINCT FROM #{deleted}) AS billed_end")
        )
        .group_by(&:first)
    end

    # Unlike a contract, a subscription bills an event at the instant it ends.
    def first_unbilled_after_subscriptions
      terminated_at = contract.organization.subscriptions.terminated
        .where(external_id: contract.external_id, on_termination_invoice: :generate)
        .maximum(:terminated_at)
      terminated_at.floor(3) + 0.001r if terminated_at
    end

    # Cards seeded before a pending contract's start moved still start on the old
    # day, from which billing would invoice periods before the contract started.
    def reseed_stale_rate_card(card)
      start_day = contract.default_rate_card_lifecycle(timezone: card.applicable_billing_timezone)[:effective_date]
      return if card.effective_date == start_day || card.starts_on_next_billing_day?(contract.started_at)

      own_anchor = card.inherited_billing_anchor?(contract.billing_anchor_date) ? nil : card.billing_anchor_date
      ContractRateCards::SeedLifecycleService.call!(contract_rate_card: card, billing_anchor_date: own_anchor, reset_billing_clock: false)
    end

    # A clock was set from the schedule its card had when seeded; phases and
    # rates edited while the contract was pending can change the cadence since.
    # A card never billed yet waits for its first billing date, so a late
    # activation still bills the periods elapsed since the start.
    def schedule_initial_billing
      created_operation = false
      cards_for_activation.find_each(batch_size: ContractRateCard::BILLING_CLOCK_BATCH_SIZE) do |card|
        reseed_stale_rate_card(card)
        clock = ContractRateCards::ResetBillingClockService.call!(contract_rate_card: card, timestamp:)
        planned_operation = clock.planned_operation
        if planned_operation && planned_operation.billing_at <= timestamp
          BillingOperations::CreateService.call!(
            contract_rate_card: card,
            action_type: card.periodic_billing_action,
            reason: BillingOperation::REASONS.fetch(:contract_activation),
            planned_operation:, units_history: ContractRateCards::UnitsHistory.initial(card, schedule: clock.schedule)
          )
          created_operation = true
        end
        # Transaction records can retain the card after this batch.
        card.rate_card.rates.reset
      end
      # The request saves one operation per card; the schedule job saves the later
      # due cycles, the current one included, then queues processing.
      BillingOperations::ScheduleJob.perform_after_commit(contract.customer_id) if created_operation
    end

    def grant_credit_allocations
      contract.billing_cycle_credit_allocations.find_each do |credit_allocation|
        CatalogWalletCreditAllocations::RecomputeNextGrantAtService.call!(credit_allocation:)
      end

      contract.billing_cycle_credit_allocations.due_for_grant(timestamp).distinct.pluck(:catalog_wallet_id).each do |catalog_wallet_id|
        CatalogWallets::SettleDueGrantsJob.perform_after_commit(catalog_wallet_id)
      end
    end

    def cards_for_activation
      contract.applied_rate_cards
        .preload(*ContractRateCard::BILLING_CLOCK_PRELOADS)
        .preload(:organization, :terms, contract: {customer: :billing_entity})
    end

    def active_sibling?
      Contract.active.exists?(organization_id: contract.organization_id, external_id: contract.external_id)
    end
  end
end
