# frozen_string_literal: true

module FixedCharges
  class DestroyService < BaseService
    include Plans::NotifiesPlanUpdate

    Result = BaseResult[:fixed_charge]

    def initialize(fixed_charge:, cascade_updates: false, notify_plan_update: false)
      @fixed_charge = fixed_charge
      @cascade_updates = cascade_updates
      @notify_plan_update = notify_plan_update

      super
    end

    notifies_plan_update(plan: -> { fixed_charge&.plan })

    def call
      return result.not_found_failure!(resource: "fixed_charge") unless fixed_charge

      ActiveRecord::Base.transaction do
        fixed_charge.discard!
        result.fixed_charge = fixed_charge

        notify_plan_update!(fixed_charge.plan)
      end

      if cascade_updates && fixed_charge.children.exists?
        FixedCharges::DestroyChildrenJob.perform_later(fixed_charge.id)
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseService::FailedResult => e
      e.result
    rescue Discard::RecordNotDiscarded => e
      result.service_failure!(code: "fixed_charge_already_deleted", message: e.message)
    end

    private

    attr_reader :fixed_charge, :cascade_updates, :notify_plan_update
  end
end
