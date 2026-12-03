# frozen_string_literal: true

module ContractRateCards
  # Attaches a rate card to a contract, pricing it through its own rate
  # phases. Authoring is pending-only: once the contract is active its cards
  # are signed. The card carries the billing lifecycle (day-grained window,
  # anchor, clock); a plan-less contract prices entirely through direct cards.
  class CreateService < BaseService
    Result = BaseResult[:contract_rate_card]

    activity_loggable(
      action: "contract_rate_card.created",
      record: -> { result.contract_rate_card }
    )

    def initialize(contract:, params:)
      @contract = contract
      @params = params.to_h.with_indifferent_access
      super
    end

    def call
      return result.not_found_failure!(resource: "contract") unless contract

      unless contract.editable?
        return result.single_validation_failure!(field: :contract, error_code: "contract_locked")
      end

      # Date column: a malformed value would silently cast to nil instead of
      # failing, so the format is rejected explicitly.
      if params[:billing_anchor_date].present? && !Utils::Datetime.valid_format?(params[:billing_anchor_date])
        return result.single_validation_failure!(field: :billing_anchor_date, error_code: "value_is_invalid")
      end

      rate_card = organization.rate_cards.find_by(code: params[:rate_card_code])
      return result.not_found_failure!(resource: "rate_card") unless rate_card

      # Fees bill in the card currency and the invoice in the contract's
      # currency (its plan's, or the customer's for a plan-less contract); a
      # mismatch must fail at configuration time, not on the first invoice.
      if rate_card.currency != contract.currency
        return result.single_validation_failure!(field: :currency, error_code: "currency_does_not_match")
      end

      contract.with_lock do
        # Re-checked under lock: the clock may have activated the contract since.
        unless contract.editable?
          return result.single_validation_failure!(field: :contract, error_code: "contract_locked")
        end

        # One card per pricing slice: a contract may hold several cards of the
        # same item only when they cover different filter slices (default + EU).
        if slice_already_priced?(rate_card)
          return result.single_validation_failure!(field: :rate_card, error_code: slice_error_code(rate_card))
        end

        billing_timezone = contract.customer.applicable_timezone
        contract_rate_card = contract.applied_rate_cards.create!(
          organization:,
          rate_card:,
          **params.slice(:billing_scope).compact,
          billing_timezone:,
          **contract.default_rate_card_lifecycle(billing_anchor_date: params[:billing_anchor_date].presence, timezone: billing_timezone)
        )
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

        result.contract_rate_card = contract_rate_card
        contract_rate_card.association(:rate_phases).reset
        SendWebhookJob.perform_after_commit("contract_rate_card.created", contract_rate_card)
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseService::FailedResult => e
      e.result
    end

    private

    attr_reader :contract, :params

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
