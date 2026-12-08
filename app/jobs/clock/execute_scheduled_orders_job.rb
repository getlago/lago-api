# frozen_string_literal: true

module Clock
  class ExecuteScheduledOrdersJob < ClockJob
    unique :until_executed, on_conflict: :log

    def perform
      # ExecuteService refuses organizations without order forms (feature_unavailable).
      Order.executable
        .where(organization_id: OrderForms::Premium.enabled_organizations.select(:id))
        .find_each do |order|
          Orders::ExecuteOrderJob.perform_later(order)
        end
    end
  end
end
