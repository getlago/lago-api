# frozen_string_literal: true

module RatePhases
  class ReplaceService < BaseService
    Result = BaseResult[:rate_phases]

    # seeding: set only by ContractRateCards::CreateService, which writes the phases of
    # the card it creates; a card added to an active contract is locked once created.
    def initialize(plan_rate_card: nil, contract_rate_card: nil, phases_params: [], emit_events: true, seeding: false)
      @plan_rate_card = plan_rate_card
      @contract_rate_card = contract_rate_card
      @phases_params = Array.wrap(phases_params).map { |phase| phase.to_h.with_indifferent_access }
      @emit_events = emit_events
      @seeding = seeding
      super
    end

    def call
      return result.not_found_failure!(resource: "applied_rate_card") unless applied_rate_card

      sequence_failure = validate_sequence
      return sequence_failure if sequence_failure

      # The lock covers the edit check too, so a contract activating (or a plan
      # gaining a subscription) concurrently cannot slip past the guard
      # mid-replace.
      applied_rate_card.with_lock do
        if !seeding && (blocked = applied_rate_card.edit_error_code)
          return result.single_validation_failure!(field: :rate_phases, error_code: blocked)
        end

        overrides = ordered_params.map { |phase| build_override(phase) }

        publish_owner_update do
          applied_rate_card.association(:rate_phases).reset
          discard_existing_phases

          result.rate_phases = ordered_params.each_with_index.map do |phase, index|
            applied_rate_card.rate_phases.create!(
              organization:,
              plan_rate_card:,
              contract_rate_card:,
              code: phase[:code],
              position: phase[:position],
              name: phase[:name],
              billing_interval_cycle_count: phase[:billing_interval_cycle_count],
              rate_override: overrides[index]
            )
          rescue ActiveRecord::RecordInvalid => e
            result.record_validation_failure!(record: e.record) { phase_field(phase, it) }.raise_if_error!
          end
        end
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    end

    private

    attr_reader :plan_rate_card, :contract_rate_card, :phases_params, :emit_events, :seeding

    def applied_rate_card
      plan_rate_card || contract_rate_card
    end

    def publish_owner_update
      event_type = plan_rate_card ? "plan_rate_card.updated" : "contract_rate_card.updated"
      if emit_events
        Utils::ActivityLog.produce_after_commit(applied_rate_card, event_type) do
          yield
          SendWebhookJob.perform_after_commit(event_type, applied_rate_card)
          result
        end
      else
        yield
      end
    end

    def organization
      applied_rate_card.organization
    end

    def discard_existing_phases
      existing_phases = applied_rate_card.rate_phases.to_a
      RateOverride.where(id: existing_phases.filter_map(&:rate_override_id)).discard_all!
      applied_rate_card.rate_phases.discard_all!
    end

    def build_override(phase)
      return if phase[:rate_override].nil?

      RateOverrides::CreateService.call(
        rate_card: applied_rate_card.rate_card,
        params: phase[:rate_override]
      ).raise_if_error!.rate_override
    rescue BaseService::ValidationFailure => e
      renamed = e.remap(result) { phase_field(phase, (it.to_sym == :base) ? :rate_override : "rate_override.#{it}") }
      result.fail_with_error!(renamed).raise_if_error!
    end

    # Phases are created in the order of their positions, but a field names the phase where the request
    # put it.
    def phase_field(phase, field)
      BaseService::ValidationFailure.item_field(:rate_phases, phases_params.index { it.equal?(phase) }, field)
    end

    def ordered_params
      @ordered_params ||= phases_params.sort_by { |phase| RatePhase.parse_position(phase[:position]) || 0 }
    end

    def validate_sequence
      if phases_params.empty?
        return result.single_validation_failure!(field: :rate_phases, error_code: "value_is_mandatory")
      end

      positions = ordered_params.map { |phase| RatePhase.parse_position(phase[:position]) }
      unless positions == (1..phases_params.size).to_a
        return result.single_validation_failure!(field: :rate_phases, error_code: "positions_must_be_contiguous")
      end

      # The timeline ends with exactly one indefinite phase (null
      # billing_interval_cycle_count): none before the last, and the last is one.
      ordered_params[0...-1].each do |phase|
        if phase[:billing_interval_cycle_count].blank?
          return result.single_validation_failure!(field: :rate_phases, error_code: "indefinite_phase_must_be_last")
        end
      end

      if ordered_params.last[:billing_interval_cycle_count].present?
        return result.single_validation_failure!(field: :rate_phases, error_code: "last_phase_must_be_indefinite")
      end

      nil
    end
  end
end
