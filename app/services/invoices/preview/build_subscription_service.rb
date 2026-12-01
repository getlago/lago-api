# frozen_string_literal: true

module Invoices
  module Preview
    class BuildSubscriptionService < BaseService
      Result = BaseResult[:subscriptions]

      def initialize(customer:, params:, billing_entity: nil)
        @customer = customer
        @params = params.presence || {}
        @billing_entity = billing_entity
        super
      end

      def call
        return result.not_found_failure!(resource: "customer") unless customer
        return result.not_found_failure!(resource: "plan") unless plan
        return result unless PaymentTerms::ValidateService.new(result, payment_term: params[:payment_term]).valid?
        return result unless valid_connections?
        return result.forbidden_failure! if params[:connections].present? && !organization.feature_flag_enabled?(:multi_connection)

        subscription = build_subscription
        build_billing_object_connections(subscription)

        result.subscriptions = [subscription]
        result
      end

      private

      attr_reader :customer, :params, :billing_entity

      delegate :organization, to: :customer

      def build_subscription
        Subscription.new(
          organization_id: organization.id,
          customer:,
          plan:,
          billing_entity: effective_billing_entity,
          subscription_at: params[:subscription_at].presence || Time.current,
          started_at: params[:subscription_at].presence || Time.current,
          billing_time:,
          payment_term: params[:payment_term] && PaymentTerm.from_h(params[:payment_term]).to_h,
          created_at: params[:subscription_at].presence || Time.current,
          updated_at: Time.current
        )
      end

      def build_billing_object_connections(subscription)
        BillingObjectConnections::BuildForResourceService.call(resource: subscription, params:)
      end

      def valid_connections?
        validator = BillingObjectConnections::ValidateService.new(result, connections: params[:connections])
        return true if validator.valid?

        result.validation_failure!(errors: {connections: validator.error_codes})
        false
      end

      def effective_billing_entity
        return nil if billing_entity.nil? || billing_entity == customer.billing_entity

        billing_entity
      end

      def billing_time
        if Subscription::BILLING_TIME.include?(params[:billing_time]&.to_sym)
          params[:billing_time]
        else
          "calendar"
        end
      end

      def plan
        @plan ||= organization.plans.parents.find_by(code: params[:plan_code])
      end
    end
  end
end
