# frozen_string_literal: true

module ChargeFilters
  class DestroyService < BaseService
    include ChargeFilters::FilterCascadable
    include Plans::NotifiesPlanUpdate

    Result = BaseResult[:charge_filter]

    def initialize(charge_filter:, cascade_updates: false, notify_plan_update: false)
      @charge_filter = charge_filter
      @cascade_updates = cascade_updates
      @notify_plan_update = notify_plan_update

      super
    end

    notifies_plan_update(plan: -> { charge_filter&.charge&.plan })

    def call
      return result.not_found_failure!(resource: "charge_filter") unless charge_filter

      # Capture values before the transaction discards them — to_h uses the kept
      # scope and would return an empty hash after discard.
      filter_values = charge_filter.to_h_with_discarded

      ActiveRecord::Base.transaction do
        deleted_at = Time.current
        charge_filter.values.update_all(deleted_at:, updated_at: deleted_at) # rubocop:disable Rails/SkipsModelValidations
        charge_filter.discard!

        result.charge_filter = charge_filter
        notify_plan_update!(charge.plan)
      end

      trigger_filter_cascade(action: "destroy", filter_values:, code: charge_filter.code)

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    attr_reader :charge_filter, :cascade_updates, :notify_plan_update

    delegate :charge, to: :charge_filter
  end
end
