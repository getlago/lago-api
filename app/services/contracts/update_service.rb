# frozen_string_literal: true

module Contracts
  # Edits a contract's authoring fields. A pending contract is fully editable,
  # and changing its plan re-materialises its rate cards and wallets onto the contract,
  # with its entitlements and taxes when the contract doesn't follow its plan.
  # Following its plan again overwrites it as a plan change does. No longer following it
  # changes neither what the contract bills nor what it grants.
  # Moving a pending contract's start or anchor re-seeds its cards' lifecycle,
  # and a start moved to today or earlier activates it. Once active, its
  # pricing and schedule are signed: only the administrative fields in
  # EDITABLE_WHILE_ACTIVE can change, and a locked field is accepted only when
  # it carries the value already stored. Finished contracts are read-only.
  # Moving the end date does not reschedule card clocks: a clock that already
  # stopped at the previous end stays stopped, and nothing restarts it yet. Only a
  # card added with a start on or after the end, which never had a clock, gets
  # one once the end moves past its start.
  class UpdateService < BaseService
    include CustomerTimezone
    include SettingsResolvable
    include ::Entitlement::Concerns::OwnerLockConcern

    # An allowlist, so a field added later starts locked on active contracts.
    EDITABLE_WHILE_ACTIVE = %i[
      name ended_at purchase_order_number billing_entity_id
      consolidate_invoice payment_method invoice_custom_section
      tax_codes connections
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

      # The rate cards depend on the currency, so it follows the status: only the current one is accepted.
      # With a new plan, it is compared with the plan's once locked.
      if params.key?(:currency) && !new_plan_requested? && params[:currency] != contract.currency
        return result.single_validation_failure!(field: :currency, error_code: "value_is_invalid")
      end

      unless Contract::LIVE_STATUSES.include?(contract.status)
        return result.single_validation_failure!(field: :contract, error_code: "contract_locked")
      end

      if params[:plan_code].present? && catalog_plan.nil?
        return result.not_found_failure!(resource: "plan")
      end

      if params.key?(:sync_from_plan) && requested_sync_from_plan.nil?
        return result.single_validation_failure!(field: :sync_from_plan, error_code: "value_is_invalid")
      end

      if (failure = settings_references_failure)
        return failure
      end

      if (failure = connections_failure)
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

      # A contract can only start following a plan it has, and that still exists.
      if requested_sync_from_plan && (catalog_plan.nil? || (catalog_plan.discarded? && !contract.sync_from_plan?))
        return result.single_validation_failure!(field: :sync_from_plan, error_code: "value_is_invalid")
      end

      # A window that already closed would never terminate — reject it. A
      # resend of the stored end date sets no new window, even once it passed.
      if params[:ended_at].present? && ended_at_in_customer_timezone <= Time.current &&
          ended_at_in_customer_timezone.to_i != contract.ended_at&.to_i
        return result.single_validation_failure!(field: :ended_at, error_code: "already_ended")
      end

      plan_changed = catalog_plan != contract.catalog_plan
      sync_from_plan = resulting_sync_from_plan?
      sync_changed = sync_from_plan != contract.sync_from_plan?
      # The contract takes the plan's rate cards and wallets, for a new plan or to follow its own again.
      plan_applied = plan_changed || (sync_changed && sync_from_plan)
      # A contract that doesn't follow its plan holds copies of all it had, which the applied plan's replace.
      copies_replaced = plan_applied && contract.catalog_plan.present? && !contract.sync_from_plan?
      # One that stops following a plan, or gets one without following it, adds copies to what it has of its own.
      copies_added = !copies_replaced && !sync_from_plan && catalog_plan.present? && (plan_changed || sync_changed)
      lock_plan_for_contract!(synced: sync_from_plan) if catalog_plan && (plan_changed || sync_changed)

      if params.key?(:currency) && new_plan_requested? && params[:currency] != catalog_plan.currency
        return result.single_validation_failure!(field: :currency, error_code: "currency_does_not_match")
      end

      previous_billing_anchor_date = contract.billing_anchor_date
      previous_started_at = contract.started_at
      previous_billing_ends_at = contract.billing_ends_at
      previously_due = contract.activation_due?(at: Time.current)

      contract.name = params[:name] if params.key?(:name)
      contract.ended_at = ended_at_in_customer_timezone if params.key?(:ended_at)
      apply_settings(contract)

      # An active contract only gets here with its locked fields unchanged;
      # writing them back would still version them on a signed contract.
      if contract.editable?
        contract.billing_anchor_date = params[:billing_anchor_date] if params.key?(:billing_anchor_date)
        contract.started_at = started_at_in_customer_timezone if params[:started_at].present?
        # Set before the plan, as a contract without a stored currency reads its plan's, and before the
        # new plan's wallets are copied, as they must have the contract's currency.
        contract.currency = catalog_plan&.currency || contract.currency if plan_changed
        contract.catalog_plan = catalog_plan if params.key?(:plan_code)
        contract.sync_from_plan = (sync_from_plan if catalog_plan) if plan_changed || sync_changed
      end
      # Omitted or null keeps the taxes, unless the plan's configuration replaces them. An empty list removes them.
      tax_codes = params[:tax_codes]
      if tax_codes.nil? && (copies_replaced || (copies_added && contract.taxes.empty?))
        tax_codes = sync_from_plan ? [] : plan_tax_codes
      end
      taxes_changed = !tax_codes.nil? && Contracts::ApplyTaxesService.call!(contract:, tax_codes:).taxes_changed
      # The taxes are part of the contract's body, so their change dates it too.
      contract.updated_at = Time.current if taxes_changed

      # Read before saving: attaching invoice sections saves the contract again,
      # which resets its saved changes.
      start_moved = contract.started_at_changed?

      # ActivateService would leave it pending past its start. Removing the plan also removes its cards.
      # One already waiting past its start can correct it. Raised, as the taxes are already written.
      if start_moved && !previously_due && contract.activation_due?(at: Time.current) &&
          (contract.awaiting_first_rate_card? || (plan_changed && contract.catalog_plan.nil?))
        result.single_validation_failure!(field: :applied_rate_cards, error_code: "value_is_mandatory").raise_if_error!
      end

      lifecycle_moved = start_moved || contract.billing_anchor_date_changed?
      contract.save!
      InvoiceCustomSections::AttachToResourceService.call!(resource: contract, params:)
      BillingObjectConnections::AttachToResourceService.call!(resource: contract, params:)

      # Activation resets the clocks itself when moving the start makes the contract due.
      activate_now = start_moved && contract.activation_due?(at: Time.current)
      reset_billing_clock = !activate_now

      # Replace the old plan's materialised cards. The destroy service also
      # discards each card's soft-deletable phases and overrides, which a bare
      # discard_all! would orphan. The old wallets and their credit allocations go first, so removing a card does not check them.
      if plan_applied
        # Tax deletion locks templates before contract wallets. Copy exactly the set locked here.
        if contract.catalog_plan && organization.catalog_wallets_enabled?
          template_ids = contract.catalog_plan.wallets.order(:id).lock("FOR SHARE").pluck(:id)
        end
        discard_wallets
        contract.applied_rate_cards.to_a.each do |card|
          ContractRateCards::DestroyService.call!(contract_rate_card: card, emit_events: false, check_credit_allocations: false)
        end
        Contracts::MaterializeRateCardsService.call!(contract:, reset_billing_clock:) if contract.catalog_plan
        if template_ids.present?
          Contracts::MaterializeWalletsService.call!(contract:, locked_template_ids: template_ids)
        end
      elsif lifecycle_moved
        start_day_floor = contract.started_at.in_time_zone(customer.applicable_timezone).beginning_of_day if start_moved
        reseed_rate_cards(previous_billing_anchor_date, previous_started_at:, start_day_floor:, reset_billing_clock:)
      end
      Contracts::MaterializeEntitlementsService.call!(contract:, keep_current: copies_added) if copies_replaced || copies_added

      start_dormant_rate_cards(previous_billing_ends_at) if contract.active? && billing_end_postponed?(previous_billing_ends_at)

      # A start moved to today or earlier takes effect now, as on create. Other
      # edits leave activation to the clock, so a contract it cannot activate
      # stays editable.
      Contracts::ActivateService.call!(contract:) if start_moved && contract.pending?
      refresh_taxed_amounts if taxes_changed

      result.contract = contract
      SendWebhookJob.perform_after_commit("contract.updated", contract)
    end

    # Draft invoices and the wallets' ongoing balances were taxed with the previous taxes. The drafts are
    # flagged after commit: a refresh locks its invoice row before its fees reference the contract.
    def refresh_taxed_amounts
      Contracts::FlagDraftInvoicesForRefreshJob.perform_after_commit(contract.id)
      CatalogWallets::RefreshJob.perform_after_commit(contract) if contract.flag_wallets_for_refresh
    end

    # The cards were seeded from the previous start and anchor: an inherited
    # start or anchor follows the contract, one set on the card is kept.
    def reseed_rate_cards(previous_billing_anchor_date, previous_started_at:, start_day_floor:, reset_billing_clock:)
      cards = contract.applied_rate_cards.preload(:terms, contract: {customer: :billing_entity})
      cards = cards.preload(*ContractRateCard::BILLING_CLOCK_PRELOADS) if reset_billing_clock

      cards.find_each(batch_size: ContractRateCard::BILLING_CLOCK_BATCH_SIZE) do |card|
        inherits_anchor = card.inherited_billing_anchor?(previous_billing_anchor_date, contract_started_at: previous_started_at)
        ContractRateCards::SeedLifecycleService.call!(
          contract_rate_card: card, billing_anchor_date: (card.billing_anchor_date unless inherits_anchor),
          start_day_floor:, reset_billing_clock:, previous_contract_started_at: previous_started_at
        )
        card.rate_card.rates.reset if reset_billing_clock
      end
    end

    def billing_end_postponed?(previous_billing_ends_at)
      previous_billing_ends_at.present? &&
        (contract.billing_ends_at.nil? || contract.billing_ends_at > previous_billing_ends_at)
    end

    # A card added to the active contract with a start on or after its end has no billing clock
    # (ContractRateCards::CreateService). Once the end moves past its start, it bills from its start.
    def start_dormant_rate_cards(previous_billing_ends_at)
      cards = contract.applied_rate_cards.preload(*ContractRateCard::BILLING_CLOCK_PRELOADS, :organization, contract: {customer: :billing_entity})
      due = false

      cards.find_each(batch_size: ContractRateCard::BILLING_CLOCK_BATCH_SIZE) do |card|
        next if card.effective_date_in_billing_timezone < previous_billing_ends_at || !card.starts_before_contract_end?

        ContractRateCards::ResetBillingClockService.call!(contract_rate_card: card)
        CatalogWalletCreditAllocations::RecomputeForRateCardService.call!(contract_rate_card: card)
        due ||= card.next_billing_at.present? && card.next_billing_at <= Time.current
      end

      # Its elapsed cycles are already due: schedule them as the clock would, without waiting for it.
      BillingOperations::ScheduleJob.perform_after_commit(customer.id) if due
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
      when :sync_from_plan
        requested_sync_from_plan != contract.sync_from_plan?
      when :status, :currency
        # Reached only with the current value: update_contract refuses another one.
        false
      else
        true
      end
    end

    # Unless the request has its own choice, a contract without a plan follows the one it gets, and a contract
    # with a plan keeps its choice for another one.
    def resulting_sync_from_plan?
      if catalog_plan.nil?
        false
      elsif params.key?(:sync_from_plan)
        requested_sync_from_plan
      else
        contract.catalog_plan.nil? || contract.sync_from_plan?
      end
    end

    # An unknown plan counts too, so that it is answered rather than the currency.
    def new_plan_requested?
      contract.editable? && params[:plan_code].present? && (catalog_plan.nil? || catalog_plan != contract.catalog_plan)
    end

    # The plan the contract ends up with: its own unless the request has a plan code. The contract keeps
    # its plan even once discarded, so a resend of the current code resolves to it instead of looking up
    # kept plans.
    def catalog_plan
      return @catalog_plan if defined?(@catalog_plan)

      @catalog_plan = if !params.key?(:plan_code)
        contract.catalog_plan
      elsif params[:plan_code].blank?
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
