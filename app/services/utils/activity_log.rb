# frozen_string_literal: true

module Utils
  class ActivityLog
    IGNORED_FIELDS = %i[updated_at].freeze
    IGNORED_EXTERNAL_CUSTOMER_ID_CLASSES = %w[BillableMetric Coupon Plan CatalogPlan BillingEntity Entitlement::Feature Entitlement::Entitlement ProductCategory Product ProductFilter RateCard RateCardRate PlanRateCard PlanWallet PlanWalletCreditAllocation].freeze
    MAX_SERIALIZED_FEES = 25
    MAX_SERIALIZED_CHARGES = 50
    MAX_SERIALIZED_CHARGE_FILTERS = 100

    SERIALIZED_INCLUDED_OBJECTS = {
      billing_entity: %i[taxes],
      catalog_plan: %i[taxes metadata],
      catalog_wallet: %i[taxes metadata credit_allocations],
      # Every rate rather than `active_rate`, one of them, so that the audit diff shows what changed.
      rate_card: %i[rates taxes],
      contract: %i[taxes],
      contract_rate_card: %i[rate_phases],
      credit_note: %i[items applied_taxes error_details],
      customer: %i[taxes integration_customers applicable_invoice_custom_sections],
      invoice: %i[customer integration_customers billing_periods subscriptions fees credits metadata applied_taxes error_details applied_invoice_custom_sections],
      plan: %i[charges fixed_charges usage_thresholds taxes minimum_commitment],
      plan_rate_card: %i[rate_phases],
      plan_wallet: %i[taxes metadata credit_allocations],
      quote: %i[owners],
      # content is an unbounded rich-text document and produce serializes the record three times
      # per log, so only the billing state is auditable here.
      quote_version: %i[billing_items],
      subscription: %i[plan],
      wallet: %i[recurring_transaction_rules]
    }.freeze

    def self.produce(*, **, &)
      new(*, **, &).produce
    end

    def self.available?
      ENV["LAGO_CLICKHOUSE_ENABLED"].present? &&
        ENV["LAGO_KAFKA_BOOTSTRAP_SERVERS"].present? &&
        ENV["LAGO_KAFKA_ACTIVITY_LOGS_TOPIC"].present?
    end

    # This method is used to produce an activity log after a commit.
    #
    # It is meant to avoid race-conditions where a asynchronous post-processing run before changes are commited to the DB.
    def self.produce_after_commit(object, activity_type, activity_id: nil, changes: nil, activity_object: nil, &)
      kwargs = {after_commit: true, activity_id:, changes:, activity_object:}.compact
      produce(object, activity_type, **kwargs, &)
    end

    # changes: a diff the caller computed, logged as given for any activity type, in place of the one
    # a block computes from the object.
    # activity_object: a render the caller built, logged in place of the object serialized when the log is sent,
    # for a record whose state at that time is not the one to log (a deleted record with its last values).
    def initialize(object, activity_type, activity_id: SecureRandom.uuid, after_commit: false, changes: nil, activity_object: nil, &block)
      @object = object
      @activity_type = activity_type
      @activity_id = activity_id
      @block = block
      @after_commit = after_commit
      @given_changes = changes
      @given_activity_object = activity_object
    end

    def produce
      return block.call if object.nil? && block

      changes = {}
      if block
        before_attrs = object_serialized if computes_changes?
        result = block.call
        return result if result.failure?

        # NOTE: This will cause any unsaved changes to be lost. So if `object` is used in `result`, the service `result`
        #       will not contain the unsaved changes.
        object.reload

        if computes_changes?
          after_attrs = object_serialized

          changes = before_attrs.each_with_object({}) do |(key, before), result|
            after = after_attrs[key]
            result[key] = [before, after] if before != after
          end
        end
      end

      run_maybe_after_commit { produce_with_diff(changes) }

      block ? result : nil
    end

    private

    attr_reader :object, :activity_type, :activity_id, :block, :after_commit, :given_changes, :given_activity_object

    # Serializing the object around the block is only worth it for a diff that is logged:
    # object_changes keeps it for updates only, and nothing is logged without Kafka.
    def computes_changes?
      return @computes_changes if defined?(@computes_changes)

      @computes_changes = self.class.available? && given_changes.nil? && activity_type.include?("updated")
    end

    def run_maybe_after_commit(&block)
      if after_commit
        AfterCommitEverywhere.after_commit(&block)
      else
        yield
      end
    end

    def produce_with_diff(changes)
      return unless self.class.available?

      current_time = Time.current.iso8601[...-1]
      KafkaProducer.produce_async(
        topic: ENV["LAGO_KAFKA_ACTIVITY_LOGS_TOPIC"],
        invalid_message_level: :warning,
        key: "#{organization_id}--#{activity_id}",
        payload: {
          activity_source:,
          api_key_id: CurrentContext.api_key_id,
          user_id: user_id,
          activity_type:,
          activity_id:,
          logged_at: current_time,
          created_at: current_time,
          resource_id: resource.id,
          resource_type: resource.class.name,
          organization_id: organization_id,
          activity_object: given_activity_object || object_serialized,
          activity_object_changes: object_changes(changes),
          external_customer_id: external_customer_id,
          external_subscription_id: external_subscription_id
        }.to_json
      )
    end

    def activity_source
      return "front" if CurrentContext.source == "graphql"

      CurrentContext.source || "system"
    end

    def user_id
      return nil if CurrentContext.api_key_id.present?
      return nil if CurrentContext.membership.blank?

      Membership.find_by(organization_id:, id: CurrentContext.membership.split("/").last)&.user_id
    end

    def object_serialized
      name = "#{object.class.name}Serializer"
      # Applied-card model names differ from their public V2 serializer names.
      serializer = case object
      when PlanRateCard then V2::PlanRateCardSerializer
      when ::Entitlement::Entitlement then V2::PlanEntitlementSerializer
      when ContractRateCard then V2::ContractAppliedRateCardSerializer
      when CatalogWallet then V2::ContractWalletSerializer
      when PlanWalletCreditAllocation then V2::CatalogWalletCreditAllocationSerializer
      # A catalog invoice logs the body its webhooks send, plus the wallet credits of a contract invoice.
      when Invoice then object.product_catalog? ? V2::InvoiceSerializer : V1::InvoiceSerializer
      else
        # V1-first keeps legacy records' existing shapes.
        "V1::#{name}".safe_constantize || "V2::#{name}".constantize
      end
      root_name = object.class.name.underscore.to_sym

      serializer.new(object, root_name:, includes: serializer_includes(root_name)).serialize
    end

    def serializer_includes(root_name)
      case root_name
      when :plan_rate_card, :contract_rate_card
        if activity_type.include?("updated")
          SERIALIZED_INCLUDED_OBJECTS[root_name]
        else
          []
        end
      when :invoice
        if object.product_catalog?
          catalog_invoice_includes
        elsif object.fees.count > MAX_SERIALIZED_FEES
          SERIALIZED_INCLUDED_OBJECTS[:invoice] - [:fees]
        else
          SERIALIZED_INCLUDED_OBJECTS[:invoice]
        end
      when :plan
        if has_many_charges_or_filters?(object)
          SERIALIZED_INCLUDED_OBJECTS[:plan] - [:charges]
        else
          SERIALIZED_INCLUDED_OBJECTS[:plan]
        end
      when :subscription
        if has_many_charges_or_filters?(object.plan)
          [{plan: SERIALIZED_INCLUDED_OBJECTS[:plan] - %i[charges fixed_charges]}]
        else
          SERIALIZED_INCLUDED_OBJECTS[:subscription]
        end
      else
        SERIALIZED_INCLUDED_OBJECTS[root_name] || []
      end
    end

    # The webhooks leave out which credits were free and which were purchased: only the log tells them apart.
    def catalog_invoice_includes
      includes = V2::InvoiceSerializer.new(object).webhook_includes
      object.contract? ? [*includes, :applied_wallet_credits] : includes
    end

    def object_changes(changes)
      return given_changes if given_changes
      return {} unless activity_type.include?("updated")

      changes.except(*IGNORED_FIELDS, *IGNORED_FIELDS.map(&:to_s))
    end

    def organization_id
      case object.class.name
      when "AppliedCoupon"
        object.coupon.organization_id
      else
        object.organization_id
      end
    end

    def resource
      case object.class.name
      when "Payment"
        object.payable
      when "AppliedCoupon"
        object.coupon
      when "WalletTransaction"
        object.wallet
      when "QuoteVersion"
        # The quote lifecycle events are named quote.*: anchor them on the quote so a single
        # resource carries the whole timeline, while activity_object keeps the version payload.
        object.quote
      when "Entitlement::Entitlement"
        # A plan entitlement change is filed under its catalog plan, while activity_object keeps the entitlement.
        object.catalog_plan
      else
        object
      end
    end

    def external_customer_id
      return nil if IGNORED_EXTERNAL_CUSTOMER_ID_CLASSES.include?(object.class.name)
      return object.external_id if object.is_a?(Customer)
      return object.contract.customer&.external_id if object.is_a?(ContractRateCard)
      return object.catalog_wallet.customer.external_id if object.is_a?(CatalogWalletCreditAllocation)

      object.customer&.external_id
    end

    def external_subscription_id
      return nil unless object.is_a?(Subscription)

      object.external_id
    end

    def has_many_charges_or_filters?(plan)
      plan.charges.count > MAX_SERIALIZED_CHARGES || plan.charge_filters.count > MAX_SERIALIZED_CHARGE_FILTERS
    end
  end
end
