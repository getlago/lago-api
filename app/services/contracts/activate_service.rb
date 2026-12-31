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
          # Stays pending, so it can still get its cards. Adding or removing one takes this row lock too.
          next if contract.awaiting_first_rate_card?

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

      closings = usage_closings(previous_contracts)
      in_advance_ids = contract.organization.contracts.where(id: previous_contracts.map(&:id) - closings.keys)
        .where(
          Fee.left_joins(:invoice).where("fees.contract_id = contracts.id").where(pay_in_advance: true)
            .where("invoices.status IS DISTINCT FROM ?", Invoice.statuses.fetch("deleted")).arel.exists
        ).ids

      previous_contracts.filter_map do |previous_contract|
        ends_at = previous_contract.billing_ends_at
        final_deleted, billed_until = closings[previous_contract.id]

        if final_deleted
          [billed_until, ends_at].min if billed_until
        elsif closings.key?(previous_contract.id) || in_advance_ids.include?(previous_contract.id)
          ends_at
        end
      end.max&.ceil(3)
    end

    # Whether each contract's final arrears invoice was deleted, which leaves its usage for the replacing
    # contract, and until when its other arrears invoices billed. Contracts that billed nothing are left
    # out: an operation processed without an invoice found nothing to bill.
    def usage_closings(previous_contracts)
      arrears = "billing_operations.action_type IN ('close_metered_arrears', 'close_fixed_arrears')"
      deleted = "invoices.status IS NOT DISTINCT FROM #{Invoice.statuses.fetch("deleted")}"
      final = "billing_operations.coverage_ended_at >= LEAST(contracts.ended_at, contracts.terminated_at)"

      BillingOperation.joins(contract_rate_card: :contract).left_joins(:invoice)
        .where(organization_id: contract.organization_id, cancelled_at: nil, contracts: {id: previous_contracts.map(&:id)})
        .where(coverage_ended_at: contract.started_at.floor(3)..)
        .where("billing_operations.processed_at IS NULL OR billing_operations.invoice_id IS NOT NULL")
        .group("contracts.id")
        .having("BOOL_OR(NOT #{deleted}) OR BOOL_OR(#{arrears} AND #{final})")
        .pluck(
          "contracts.id",
          Arel.sql("BOOL_OR(#{arrears} AND #{deleted} AND #{final}) AS final_deleted"),
          Arel.sql("MAX(billing_operations.coverage_ended_at) FILTER (WHERE #{arrears} AND NOT #{deleted}) AS billed_until")
        )
        .to_h { |id, *closing| [id, closing] }
    end

    # Unlike a contract, a subscription bills an event at the instant it ends. When its final invoice
    # was skipped or deleted, it billed until the end of its last invoiced period, or until its last
    # progressive invoice.
    def first_unbilled_after_subscriptions
      previous_subscriptions = contract.organization.subscriptions.terminated
        .where(external_id: contract.external_id, terminated_at: contract.started_at.floor(3)..)
      return if previous_subscriptions.none?

      deleted = "invoices.status IS NOT DISTINCT FROM #{Invoice.statuses.fetch("deleted")}"
      reason = "invoice_subscriptions.invoicing_reason"
      usage_invoices = "#{reason} IN ('subscription_periodic', 'subscription_terminating', 'progressive_billing')"

      billed_until = previous_subscriptions
        .joins("LEFT JOIN invoice_subscriptions ON invoice_subscriptions.subscription_id = subscriptions.id AND #{usage_invoices}")
        .joins("LEFT JOIN invoices ON invoices.id = invoice_subscriptions.invoice_id")
        .group("subscriptions.id")
        .pluck(
          :terminated_at,
          Arel.sql("subscriptions.on_termination_invoice = 'skip' OR COALESCE(BOOL_OR(#{reason} = 'subscription_terminating' AND #{deleted}), FALSE) AS final_missing"),
          Arel.sql(
            "MAX(CASE #{reason} WHEN 'progressive_billing' THEN invoice_subscriptions.timestamp ELSE invoice_subscriptions.charges_to_datetime END) " \
            "FILTER (WHERE NOT #{deleted}) AS billed_until"
          )
        )
        .filter_map { |terminated_at, final_missing, last_period_end| final_missing ? last_period_end : terminated_at }
        .max

      billed_until.floor(3) + 0.001r if billed_until
    end

    # Cards seeded before a pending contract's start moved later still start on the
    # old day, from which billing would invoice periods before the contract started.
    # A card starting after the contract keeps its own date.
    def reseed_stale_rate_card(card)
      start_day = contract.default_rate_card_lifecycle(timezone: card.applicable_billing_timezone)[:effective_date]
      # A card on a later day, its own or the one rounded up from the start, keeps it. A legacy card
      # without a stored timezone was seeded on the start, in the customer's timezone of the time.
      return if card.effective_date > start_day && card.billing_timezone
      return if card.effective_date == start_day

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
