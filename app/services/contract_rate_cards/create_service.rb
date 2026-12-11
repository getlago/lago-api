# frozen_string_literal: true

module ContractRateCards
  # Attaches a rate card to a contract, pricing it through its own rate
  # phases. A draft or pending contract's card starts with the contract; a card
  # added to an active contract starts on its own date and joins the cycle in
  # progress, while the cards already there stay signed. The card carries the
  # billing lifecycle (day-grained window, anchor, clock); a plan-less contract
  # prices entirely through direct cards.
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

        # A draft or pending contract's cards start with it until a dated start can be kept
        # through a change of the contract's start.
        if params[:start_date].present? && !adding_to_active_contract
          return result.single_validation_failure!(field: :start_date, error_code: "contract_not_active")
        end

        if start_date && start_date < contract.default_rate_card_lifecycle[:effective_date]
          return result.single_validation_failure!(field: :start_date, error_code: "start_date_before_contract_start")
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
          **lifecycle
        )
        # A card starting once its contract has ended, as planned or terminated, would never bill.
        unless contract_rate_card.starts_before_contract_end?
          return result.single_validation_failure!(field: :start_date, error_code: "start_date_after_contract_end")
        end

        contract_rate_card.save!
        contract_rate_card.being_added = adding_to_active_contract
        contract_rate_card.terms.create!(organization:, units: params[:units], effective_date: contract_rate_card.effective_date) if params[:units].present?

        # Phases can be authored atomically with the card: a provided sequence
        # goes through the same validations as the single-phase ops (an
        # explicit empty list is rejected there) and a failure rolls the whole
        # create back. Omitted or null, the card starts on a single default
        # terminal phase.
        if params.key?(:rate_phases) && !params[:rate_phases].nil?
          RatePhases::ReplaceService.call!(contract_rate_card:, phases_params: params[:rate_phases], emit_events: false)
        else
          RatePhases::CreateService.call!(contract_rate_card:, params: {code: "default", position: 1}, emit_events: false)
        end
        ContractRateCards::SeedLifecycleService.call!(
          contract_rate_card:,
          billing_anchor_date: params[:billing_anchor_date].presence
        )

        contract_rate_card.being_added = false

        # Due coverage of the cycle in progress (an advance card) is scheduled as the clock
        # would at its next pass, without waiting for it.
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

    # Canceled and terminated contracts take no card; an active one takes new cards only.
    def accepts_cards?
      contract.editable? || (accept_active_contract && contract.active?)
    end

    def lifecycle
      lifecycle = contract.default_rate_card_lifecycle(billing_anchor_date: params[:billing_anchor_date].presence)
      return lifecycle unless adding_to_active_contract

      # Saved once: the card joins the cycle in progress at this instant, and a start date
      # switches at midnight in the customer's timezone.
      added_at = Time.current
      configured_date = start_date || added_at.in_time_zone(contract.customer.applicable_timezone).to_date
      lifecycle.merge(effective_date: configured_date, added_to_active_contract_at: added_at)
    end

    # Date only (YYYY-MM-DD): a datetime would hide which midnight starts the card.
    def start_date
      return @start_date if defined?(@start_date)

      value = params[:start_date]
      @start_date = if value.instance_of?(Date)
        value
      elsif value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}\z/)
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
