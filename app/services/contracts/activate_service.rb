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
      billed_until = [last_billed_contract_end, last_billed_subscription_end].compact.max
      return if billed_until.nil? || billed_until <= contract.started_at

      billing_anchor_date = contract.effective_billing_anchor_date
      # Events are dated to the millisecond: one in the last billed millisecond is already billed.
      contract.started_at = billed_until.ceil(3)
      contract.billing_anchor_date = billing_anchor_date if billing_anchor_date != contract.effective_billing_anchor_date
    end

    # Deleting the final draft invoice leaves its usage unbilled, for the replacing contract to take over.
    def last_billed_contract_end
      contract.organization.contracts.terminated
        .where(external_id: contract.external_id, terminated_at: contract.started_at..)
        .reject { final_invoice_deleted?(it) }
        .filter_map(&:billing_ends_at).max
    end

    def final_invoice_deleted?(previous_contract)
      BillingOperation.joins(:invoice).merge(Invoice.deleted)
        .where(organization_id: previous_contract.organization_id, contract_rate_card_id: previous_contract.applied_rate_cards.select(:id))
        .exists?(coverage_ended_at: previous_contract.billing_ends_at..)
    end

    def last_billed_subscription_end
      contract.organization.subscriptions.terminated
        .where(external_id: contract.external_id, on_termination_invoice: :generate)
        .maximum(:terminated_at)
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
