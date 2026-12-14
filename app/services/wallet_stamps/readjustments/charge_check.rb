# frozen_string_literal: true

module WalletStamps
  module Readjustments
    # Whether the plan can price the usage of a metric on a subscription: a sum metric, one standard
    # charge billed in arrears with its own amount. Returns the charge, or the reason it cannot.
    class ChargeCheck < BaseService
      Result = BaseResult[:charge, :skip]

      def initialize(subscription:, billable_metric:)
        @subscription = subscription
        @billable_metric = billable_metric

        super
      end

      def call
        charges = subscription.plan.charges.where(billable_metric_id: billable_metric.id).to_a
        charge = charges.first
        reason = unsupported_reason(charges, charge)

        if reason
          result.skip = {reason:, billable_metric_id: billable_metric.id, charge_id: charge&.id}
        else
          result.charge = charge
        end

        result
      end

      private

      attr_reader :subscription, :billable_metric

      def unsupported_reason(charges, charge)
        if !billable_metric.sum_agg? || billable_metric.recurring? || billable_metric.rounding_function.present?
          :metric_not_supported
        elsif charges.empty?
          :no_charge_on_metric
        elsif charges.size != 1
          :several_charges_on_metric
        elsif !charge.standard? || charge.pay_in_advance? || charge.applied_pricing_unit.present?
          :charge_not_supported
        elsif charge.properties["amount"].blank?
          :charge_without_amount
        end
      end
    end
  end
end
