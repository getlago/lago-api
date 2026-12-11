# frozen_string_literal: true

module Contracts
  # Edits a contract's authoring fields. A pending contract is fully editable,
  # and changing its plan re-materialises its rate cards and wallets onto the contract.
  # Moving a pending contract's start or anchor re-seeds its cards' lifecycle,
  # and a start moved to today or earlier activates it. Once active, its
  # pricing and schedule are signed: only the administrative fields in
  # EDITABLE_WHILE_ACTIVE can change, and a locked field is accepted only when
  # it carries the value already stored. Finished contracts are read-only.
  # Extending or clearing an active contract's end replans its card clocks from
  # their completed billing, except a card whose last billed cycle was partial.
  # Bringing the end forward is left to termination at the new end.
  class UpdateService < BaseService
    include CustomerTimezone
    include SettingsResolvable

    # An allowlist, so a field added later starts locked on active contracts.
    EDITABLE_WHILE_ACTIVE = %i[
      name ended_at purchase_order_number billing_entity_id
      consolidate_invoice payment_method invoice_custom_section
    ].freeze

    Result = BaseResult[:contract, :payment_method]

    activity_loggable(
      action: "contract.updated",
      record: -> { contract }
    )

    def initialize(contract:, params:)
      @contract = contract
      @params = params.to_h.with_indifferent_access
      super
    end

    def call
      return result.not_found_failure!(resource: "contract") unless contract

      # Match scheduling's customer-first lock order before the contract lock.
      ActiveRecord::Base.transaction do
        Customers::LockService.call!(customer:, scope: :billing_schedule) do
          # The clock may activate a pending contract while it is edited, and
          # the edit must then obey the active rules.
          contract.lock!
          update_contract
        end
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseService::FailedResult => e
      e.result
    rescue BaseLockService::FailedToAcquireLock => e
      result.lock_acquisition_failure!(message: e.message, error: e)
    end

    private

    attr_reader :contract, :params

    delegate :organization, :customer, to: :contract

    def update_contract
      # Only publishing and cancelling change a status, so another one is refused rather than
      # ignored. The current one is accepted: a client resending the contract it read carries it.
      if params.key?(:status) && params[:status] != contract.status
        return result.single_validation_failure!(field: :status, error_code: "value_is_invalid")
      end

      unless Contract::LIVE_STATUSES.include?(contract.status)
        return result.single_validation_failure!(field: :contract, error_code: "contract_locked")
      end

      if params[:plan_code].present? && catalog_plan.nil?
        return result.not_found_failure!(resource: "plan")
      end

      if (failure = settings_references_failure)
        return failure
      end

      # Reject malformed dates, but let an explicit null clear the field. A bare
      # present? check would treat false or "" as absent, silently clearing the
      # column instead of rejecting the bad value.
      %i[billing_anchor_date started_at ended_at].each do |field|
        next unless params.key?(field)
        next if params[field].nil?

        unless Utils::Datetime.valid_format?(params[field])
          return result.single_validation_failure!(field:, error_code: "value_is_invalid")
        end
      end

      if contract.active? && locked_field_changed?
        return result.single_validation_failure!(field: :contract, error_code: "contract_locked")
      end

      # A window that already closed would never terminate — reject it. A
      # resend of the stored end date sets no new window, even once it passed.
      if params[:ended_at].present? && ended_at_in_customer_timezone <= Time.current &&
          ended_at_in_customer_timezone.to_i != contract.ended_at&.to_i
        return result.single_validation_failure!(field: :ended_at, error_code: "already_ended")
      end

      plan_changed = params.key?(:plan_code) && catalog_plan != contract.catalog_plan
      previous_billing_anchor_date = contract.billing_anchor_date
      previous_started_at = contract.started_at

      contract.name = params[:name] if params.key?(:name)
      contract.ended_at = ended_at_in_customer_timezone if params.key?(:ended_at)
      apply_settings(contract)

      # An active contract only gets here with its locked fields unchanged;
      # writing them back would still version them on a signed contract.
      if contract.editable?
        contract.billing_anchor_date = params[:billing_anchor_date] if params.key?(:billing_anchor_date)
        contract.started_at = started_at_in_customer_timezone if params[:started_at].present?
        contract.catalog_plan = catalog_plan if params.key?(:plan_code)
      end
      # Read before saving: attaching invoice sections saves the contract again,
      # which resets its saved changes.
      start_moved = contract.started_at_changed?
      lifecycle_moved = start_moved || contract.billing_anchor_date_changed?
      end_extended = contract.active? && end_extended?
      contract.save!
      InvoiceCustomSections::AttachToResourceService.call!(resource: contract, params:)

      # Activation resets the clocks itself when moving the start makes the contract due.
      activate_now = start_moved && contract.activation_due?(at: Time.current)
      reset_billing_clock = !activate_now

      # Replace the old plan's materialised cards. The destroy service also
      # discards each card's soft-deletable phases and overrides, which a bare
      # discard_all! would orphan.
      if plan_changed
        contract.applied_rate_cards.to_a.each do |card|
          ContractRateCards::DestroyService.call!(contract_rate_card: card, emit_events: false)
        end
        Contracts::MaterializeRateCardsService.call!(contract:, reset_billing_clock:) if contract.catalog_plan
        discard_wallets
        if contract.catalog_plan && organization.catalog_wallets_enabled?
          Contracts::MaterializeWalletsService.call!(contract:)
        end
      elsif lifecycle_moved
        start_day_floor = contract.started_at.in_time_zone(customer.applicable_timezone).beginning_of_day if start_moved
        reseed_rate_cards(previous_billing_anchor_date, previous_started_at:, start_day_floor:, reset_billing_clock:)
      end
      restart_billing_clocks if end_extended

      # A start moved to today or earlier takes effect now, as on create. Other
      # edits leave activation to the clock, so a contract it cannot activate
      # stays editable.
      Contracts::ActivateService.call!(contract:) if start_moved && contract.pending?

      result.contract = contract
      SendWebhookJob.perform_after_commit("contract.updated", contract)
    end

    # The cards were seeded from the previous start and anchor: an inherited
    # anchor follows the contract, one set on the card is kept.
    def reseed_rate_cards(previous_billing_anchor_date, previous_started_at:, start_day_floor:, reset_billing_clock:)
      cards = contract.applied_rate_cards.preload(:terms, contract: {customer: :billing_entity})
      cards = cards.preload(*ContractRateCard::BILLING_CLOCK_PRELOADS) if reset_billing_clock

      cards.find_each(batch_size: ContractRateCard::BILLING_CLOCK_BATCH_SIZE) do |card|
        inherits_anchor = card.inherited_billing_anchor?(previous_billing_anchor_date, contract_started_at: previous_started_at)
        ContractRateCards::SeedLifecycleService.call!(
          contract_rate_card: card, billing_anchor_date: (card.billing_anchor_date unless inherits_anchor),
          start_day_floor:, reset_billing_clock:
        )
        card.rate_card.rates.reset if reset_billing_clock
      end
    end

    # Adding an end to an open-ended contract or bringing it forward is not an extension.
    def end_extended?
      previous_ended_at = contract.ended_at_was
      previous_ended_at.present? && (contract.ended_at.nil? || contract.ended_at > previous_ended_at)
    end

    # A card whose schedule ran out at the previous end has no cursor: replan it
    # from its completed billing, as a rate edit does.
    def restart_billing_clocks
      contract.applied_rate_cards.preload(*ContractRateCard::BILLING_CLOCK_PRELOADS)
        .find_each(batch_size: ContractRateCard::BILLING_CLOCK_BATCH_SIZE) do |card|
          next if partial_final_cycle_billed?(card)

          ContractRateCards::ResetBillingClockService.call!(contract_rate_card: card)
          card.rate_card.rates.reset
        end
    end

    # next_obligation skips the cycle holding the stub's end, so a reset would
    # leave the stub's remainder unbilled: the card stays as it was.
    def partial_final_cycle_billed?(card)
      previous = card.latest_completed_periodic_operation
      # Without rates the schedule cannot be built, and the reset clears the clock.
      return false unless previous&.coverage_ended_at && card.rate_card.rates.to_a.any?

      schedule = Billing::RateCards::BuildScheduleService.call!(contract_rate_card: card).schedule
      obligation = schedule.obligation_at(previous.coverage_ended_at)
      obligation.present? && obligation.coverage_started_at < previous.coverage_ended_at
    end

    # The wallets came from the previous plan, as the rate cards did. Their scope, taxes and metadata stay on the
    # discarded wallets; their alerts are deleted for good.
    def discard_wallets
      UsageMonitoring::CatalogWalletAlerts::DeleteAllService.call!(catalog_wallets: contract.wallets)
      contract.wallets.find_each do |wallet|
        deleted_at = Time.current
        wallet.credit_allocations.update_all(deleted_at:, updated_at: deleted_at) # rubocop:disable Rails/SkipsModelValidations
        wallet.discard!
      end
    end

    def locked_field_changed?
      (params.keys.map(&:to_sym) - EDITABLE_WHILE_ACTIVE).any? { |field| changes?(field) }
    end

    # Forms resend every field, so an unchanged locked value is not an edit.
    def changes?(field)
      case field
      when :plan_code
        catalog_plan != contract.catalog_plan
      when :started_at
        params[:started_at].present? && started_at_in_customer_timezone.to_i != contract.started_at.to_i
      when :billing_anchor_date
        # A blank stored anchor falls back to the start date, which a form shows.
        [contract.billing_anchor_date, contract.effective_billing_anchor_date].exclude?(params[:billing_anchor_date]&.to_date)
      when :status
        # Reached only with the current status: update_contract refuses another one.
        false
      else
        true
      end
    end

    # The contract keeps its plan even once discarded, so a resend of the
    # current code resolves to it instead of looking up kept plans.
    def catalog_plan
      return @catalog_plan if defined?(@catalog_plan)

      @catalog_plan = if params[:plan_code].blank?
        nil
      elsif params[:plan_code] == contract.catalog_plan&.code
        contract.catalog_plan
      else
        organization.catalog_plans.find_by(code: params[:plan_code])
      end
    end

    # Raw source values for the CustomerTimezone *_in_customer_timezone readers.
    def started_at
      params[:started_at].presence
    end

    def ended_at
      params[:ended_at].presence
    end
  end
end
