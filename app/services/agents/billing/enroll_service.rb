# frozen_string_literal: true

module Agents
  module Billing
    class EnrollService < BaseService
      Result = BaseResult[:subscription, :wallet]

      def initialize(storefront:, registration:, plan_code:)
        @storefront = storefront
        @registration = registration
        @plan_code = plan_code

        super
      end

      def call
        return result.single_validation_failure!(field: :plan_code, error_code: "plan_not_sold") unless sold_plan && plan
        return result.single_validation_failure!(field: :plan_code, error_code: "plan_not_usage_only") unless X402::PlanEligibility.usage_only?(plan)

        ActiveRecord::Base.transaction do
          # A deletion of the storefront locks it for update, so it waits for the enrollments in progress.
          storefront.lock!("FOR SHARE")
          registration.lock!

          customer = registration.customer || create_customer
          result.wallet = registration.wallet
          lock_wallet_stamps(customer) unless result.wallet
          if result.wallet && result.wallet.currency != plan.amount_currency
            result.single_validation_failure!(field: :plan_code, error_code: "currencies_does_not_match").raise_if_error!
          end

          current = registration.subscription
          if current && (current.plan.parent_id || current.plan_id) == plan.id
            result.subscription = current
          else
            result.forbidden_failure!(code: "too_many_requests").raise_if_error! if current && plan_change_at_limit?

            # A new subscription on the agent's external id, or Lago's plan change when one is active.
            result.subscription = create_subscription(customer)
            apply_topup_limits if result.wallet
            count_plan_change if current
          end

          result.wallet ||= create_wallet(customer)
        end

        result
      rescue BaseService::FailedResult => e
        result.fail_with_error!(e)
      rescue ActiveRecord::RecordNotFound
        result.not_found_failure!(resource: "agent_storefront")
      end

      private

      attr_reader :storefront, :registration, :plan_code

      def sold_plan
        @sold_plan ||= storefront.sold_plan(plan_code)
      end

      def plan
        @plan ||= storefront.plans_for_sale.find_by(code: plan_code)
      end

      def plan_change_at_limit?
        ::Auth::AttemptsThrottle.at_limit?(:agent_plan_change_per_registration, registration.id)
      end

      def count_plan_change
        ::Auth::AttemptsThrottle.hit!(:agent_plan_change_per_registration, registration.id)
      end

      # Wallets::CreateService takes this lock under the flag and then writes the customer row, while
      # Subscriptions::CreateService locks the row first: the lock comes before the customer row here too.
      def lock_wallet_stamps(customer)
        return unless storefront.organization.feature_flag_enabled?(:top_prio_wallet_stamping)

        ::Customers::LockService.call!(customer:, scope: :wallet_stamp) {}
      end

      def create_customer
        # The owner's e-mail lives on the customer, so a claim belongs to the customer it was verified on. The
        # merchant deleted the previous one: the new customer starts unclaimed, and the owner can claim it again.
        registration.claims.delete_all

        ::Customers::CreateService.call!(
          organization_id: storefront.organization_id,
          external_id: Agents::ExternalIds.customer(registration),
          name: "Agent · #{registration.id}",
          finalize_zero_amount_invoice: :skip,
          exclude_from_dunning_campaign: true
        ).customer
      end

      def create_subscription(customer)
        subscription = ::Subscriptions::CreateService.call!(
          customer:,
          plan:,
          params: {external_id: Agents::ExternalIds.subscription(registration), external_customer_id: customer.external_id, billing_time: :calendar}
        ).subscription

        if subscription.active? && (subscription.plan.parent_id || subscription.plan_id) == plan.id
          subscription
        else
          result.single_validation_failure!(field: :plan_code, error_code: "plan_change_deferred").raise_if_error!
        end
      end

      # The wallet keeps its credits; its top-up limits follow the plan the agent moves to.
      def apply_topup_limits
        ::Wallets::UpdateService.call!(
          wallet: result.wallet,
          params: {paid_top_up_min_amount_cents: sold_plan["minimum_topup_cents"], paid_top_up_max_amount_cents: sold_plan["maximum_topup_cents"]}
        )
        result.wallet.reload
      end

      def create_wallet(customer)
        ::Wallets::CreateService.call!(
          params: {
            organization_id: storefront.organization_id,
            customer:,
            code: Agents::Registration::WALLET_CODE,
            name: storefront.name,
            currency: plan.amount_currency,
            rate_amount: 1,
            paid_top_up_min_amount_cents: sold_plan["minimum_topup_cents"],
            paid_top_up_max_amount_cents: sold_plan["maximum_topup_cents"]
          }
        ).wallet
      end
    end
  end
end
