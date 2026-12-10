# frozen_string_literal: true

module Invoices
  module Preview
    class SubscriptionPlanChangeService < BaseService
      Result = BaseResult[:subscriptions]

      def initialize(current_subscription:, target_plan_code:, params: {})
        @current_subscription = current_subscription
        @target_plan_code = target_plan_code
        @params = params
        super
      end

      def call
        return result.not_found_failure!(resource: "subscription") unless current_subscription
        return result.not_found_failure!(resource: "plan") unless target_plan
        return result unless PaymentTerms::ValidateService.new(result, payment_term: params[:payment_term]).valid?
        return result unless valid_connections?
        return result.forbidden_failure! if params[:connections].present? && !organization.feature_flag_enabled?(:multi_connection)

        if target_plan.id == current_subscription.plan_id
          return result.single_validation_failure!(
            error_code: "new_plan_should_be_different_from_existing_plan"
          )
        end

        return result unless build_billing_connections

        result.subscriptions = [
          terminated_current_subscription,
          (new_subscription if target_plan.pay_in_advance?)
        ].compact

        result
      end

      private

      attr_reader :current_subscription, :target_plan_code, :params

      delegate :organization, :customer, to: :current_subscription

      def valid_connections?
        validator = BillingObjectConnections::ValidateService.new(result, connections: params[:connections])
        return true if validator.valid?

        result.validation_failure!(errors: {connections: validator.error_codes})
        false
      end

      def terminated_current_subscription
        current_subscription.terminated_at = termination_date
        current_subscription.status = :terminated

        current_subscription.next_subscriptions.build(
          **new_subscription.attributes
        )

        current_subscription
      end

      def new_subscription
        @new_subscription ||= Subscription.new(
          organization_id: organization.id,
          customer:,
          plan: target_plan,
          name: target_plan.name,
          external_id: current_subscription.external_id,
          previous_subscription_id: current_subscription.id,
          subscription_at: current_subscription.subscription_at,
          billing_time: current_subscription.billing_time,
          ending_at: current_subscription.ending_at,
          payment_term: carried_over_payment_term,
          status: :active,
          started_at: new_subscription_started_at,
          created_at: Time.current
        )
      end

      # NOTE: Same carry-over as Subscriptions::PlanUpgradeService, so the preview matches the upgrade.
      def carried_over_payment_term
        if params.key?(:payment_term)
          params[:payment_term] && PaymentTerm.from_h(params[:payment_term]).to_h
        else
          current_subscription.payment_term
        end
      end

      def build_billing_connections
        if params.key?(:connections)
          resolve_connections
        else
          carry_over_connections
        end
      end

      def resolve_connections
        resolve_result = BillingObjectConnections::BuildForResourceService.call(resource: new_subscription, params:)
        return true if resolve_result.success?

        result.fail_with_error!(resolve_result.error)
        false
      end

      def carry_over_connections
        current_subscription.billing_object_connections.each do |connection|
          new_subscription.billing_object_connections.new(
            organization_id: connection.organization_id,
            category: connection.category,
            behavior: connection.behavior,
            payment_provider_customer: connection.payment_provider_customer,
            integration_customer: connection.integration_customer
          )
        end
      end

      def new_subscription_started_at
        return Time.current if upgrade?

        date_service.next_period_started_at
      end

      def termination_date
        return Time.current if upgrade?

        date_service.end_of_period + 1.day
      end

      def date_service
        @date_service ||= Subscriptions::DatesService
          .new_instance(current_subscription, Time.current, current_usage: true)
      end

      def upgrade?
        target_plan.yearly_amount_cents >= current_subscription.plan.yearly_amount_cents
      end

      def target_plan
        @target_plan ||= organization.plans.parents.find_by(code: target_plan_code)
      end
    end
  end
end
