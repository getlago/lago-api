# frozen_string_literal: true

module Clock
  class ExpireOrderFormsJob < ClockJob
    unique :until_executed, on_conflict: :log

    def perform
      # ExpireService refuses organizations without order forms (feature_unavailable).
      OrderForm.expirable
        .where(organization_id: OrderForms::Premium.enabled_organizations.select(:id))
        .find_each do |order_form|
          OrderForms::ExpireOrderFormJob.perform_later(order_form)
        end
    end
  end
end
