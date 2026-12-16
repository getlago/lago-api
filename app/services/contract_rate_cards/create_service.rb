# frozen_string_literal: true

module ContractRateCards
  # Attaches a rate card to a contract, pricing it through its own rate
  # phases. A card starts on its own date, never before the contract, or without
  # one with the contract, or today on an active contract, where the cards already
  # there stay signed. A past start bills the elapsed cycles, as a contract created
  # with a past start does. The card carries the billing lifecycle (day-grained
  # window, anchor, clock); a plan-less contract prices entirely through direct cards.
  class CreateService < BaseService
    Result = BaseResult[:contract_rate_card]

    activity_loggable(
      action: "contract_rate_card.created",
      record: -> { result.contract_rate_card }
    )

    def initialize(contract:, params:, accept_active_contract: true)
      @contract = contract
      @params = params.to_h.with_indifferent_access
      @accept_active_contract = accept_active_contract
      super
    end

    def call
      return result.not_found_failure!(resource: "contract") unless contract

      unless accepts_cards?
        return result.single_validation_failure!(field: :contract, error_code: "contract_locked")
      end

      # Date column: a malformed value would silently cast to nil instead of
      # failing, so the format is rejected explicitly.
      if params[:billing_anchor_date].present? && !Utils::Datetime.valid_format?(params[:billing_anchor_date])
        return result.single_validation_failure!(field: :billing_anchor_date, error_code: "value_is_invalid")
      end

      if params[:start_date].present? && start_date.nil?
        return result.single_validation_failure!(field: :start_date, error_code: "value_is_invalid")
      end

      rate_card = organization.rate_cards.find_by(code: params[:rate_card_code])
      return result.not_found_failure!(resource: "rate_card") unless rate_card

      # Fees bill in the card currency and the invoice in the contract's
      # currency (its plan's, or the customer's for a plan-less contract); a
      # mismatch must fail at configuration time, not on the first invoice.
      if rate_card.currency != contract.currency
        return result.single_validation_failure!(field: :currency, error_code: "currency_does_not_match")
      end

      @adding_to_active_contract = contract.active?
      with_contract_lock do
        # Re-checked under lock: the contract may have been canceled or terminated since, and
        # a pending one activated since would bill this card from its start, not from today.
        unless accepts_cards? && contract.active? == adding_to_active_contract
          return result.single_validation_failure!(field: :contract, error_code: "contract_locked")
        end

        # One card per pricing slice: a contract may hold several cards of the
        # same item only when they cover different filter slices (default + EU).
        if slice_already_priced?(rate_card)
          return result.single_validation_failure!(field: :rate_card, error_code: slice_error_code(rate_card))
        end

        contract_rate_card = ContractRateCard.new(
          organization:,
          contract:,
          rate_card:,
          **params.slice(:billing_scope).compact,
          **lifecycle,
          added_to_active_contract_at: (Time.current if adding_to_active_contract)
        )
        contract_rate_card.save!
        contract_rate_card.terms.create!(organization:, units: params[:units], effective_date: contract_rate_card.effective_date) if params[:units].present?

        # Phases can be authored atomically with the card: a provided sequence
        # goes through the same validations as the single-phase ops (an
        # explicit empty list is rejected there) and a failure rolls the whole
        # create back. Omitted or null, the card starts on a single default
        # terminal phase.
        if params.key?(:rate_phases) && !params[:rate_phases].nil?
          RatePhases::ReplaceService.call!(contract_rate_card:, phases_params: params[:rate_phases], emit_events: false, seeding: true)
        else
          RatePhases::CreateService.call!(contract_rate_card:, params: {code: "default", position: 1}, emit_events: false, seeding: true)
        end
        ContractRateCards::ResetBillingClockService.call!(contract_rate_card:)
        grant_credit_allocations(contract_rate_card) if adding_to_active_contract && organization.catalog_wallets_enabled?

        # Elapsed cycles of a past start, and an advance card's current one, are already due:
        # schedule them as the clock would at its next pass, without waiting for it.
        if adding_to_active_contract && contract_rate_card.next_billing_at && contract_rate_card.next_billing_at <= Time.current
          BillingOperations::ScheduleJob.perform_after_commit(contract.customer_id)
        end

        result.contract_rate_card = contract_rate_card
        contract_rate_card.association(:rate_phases).reset
        SendWebhookJob.perform_after_commit("contract_rate_card.created", contract_rate_card)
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

    attr_reader :contract, :params, :accept_active_contract, :adding_to_active_contract

    # A card added to an active contract sets its own billing clock, so it follows the lock order
    # of contract billing: the billing-schedule lock, then the contract row. A draft or pending
    # contract's card has no clock running yet and only needs the row.
    def with_contract_lock(&)
      if adding_to_active_contract
        Customers::LockService.call!(customer: contract.customer, scope: :billing_schedule) do
          contract.lock!
          yield
        end
      else
        contract.with_lock(&)
      end
    end

    # Activation set the grant date of each allocation, which stays unset on a slice with no card:
    # the card now pricing it gives its cycles, elapsed ones included.
    def grant_credit_allocations(contract_rate_card)
      credit_allocations = contract.billing_cycle_credit_allocations.naming_slice_of(contract_rate_card.rate_card).order(:id).to_a
      return if credit_allocations.empty?

      # The slice has no other card, so every allocation on it follows this one.
      schedule = if contract_rate_card.rate_card.rates.to_a.any? && contract_rate_card.starts_before_contract_end?
        Billing::RateCards::BuildScheduleService.call!(contract_rate_card:).schedule
      end
      credit_allocations.each do |credit_allocation|
        CatalogWalletCreditAllocations::RecomputeNextGrantAtService.call!(credit_allocation:, source_card: contract_rate_card, schedule:)
      end

      now = Time.current
      credit_allocations.select { it.next_grant_at && it.next_grant_at <= now }.map(&:catalog_wallet_id).uniq.each do |catalog_wallet_id|
        CatalogWallets::SettleDueGrantsJob.perform_after_commit(catalog_wallet_id)
      end
    end

    # Canceled and terminated contracts take no card; an active one takes new cards only.
    def accepts_cards?
      contract.editable? || (accept_active_contract && contract.active?)
    end

    # A start date switches at midnight in the timezone the card stores, the customer's when it is
    # created. A date before the contract's start starts the card with the contract, as plan cards
    # copied onto it do.
    def lifecycle
      attributes = contract.rate_card_creation_attributes(billing_anchor_date: params[:billing_anchor_date].presence)
      configured_date = start_date
      configured_date ||= Time.current.in_time_zone(attributes[:billing_timezone]).to_date if adding_to_active_contract
      return attributes unless configured_date

      attributes.merge(effective_date: [configured_date, attributes[:effective_date]].max)
    end

    # Date only (YYYY-MM-DD): a datetime would hide which midnight starts the card.
    def start_date
      return @start_date if defined?(@start_date)

      value = params[:start_date]
      @start_date = if value.instance_of?(Date)
        value
      elsif value.is_a?(String) && value.match?(Regex::ISO8601_DATE)
        Utils::Datetime.parse_iso8601_date(value)
      end
    end

    def slice_error_code(rate_card)
      if rate_card.product_filter_id
        "product_filter_already_priced"
      else
        "product_already_priced"
      end
    end

    def slice_already_priced?(rate_card)
      contract.applied_rate_cards.joins(:rate_card).exists?(
        rate_cards: {
          product_id: rate_card.product_id,
          product_filter_id: rate_card.product_filter_id
        }
      )
    end

    def organization
      contract.organization
    end
  end
end
