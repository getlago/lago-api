# frozen_string_literal: true

module Wallets
  class UpdateService < BaseService
    Result = BaseResult[:wallet, :billable_metrics, :billable_metric_identifiers, :payment_method]

    def initialize(wallet:, params:, partial_metadata: false)
      @wallet = wallet
      @params = params
      @partial_metadata = partial_metadata

      super
    end

    activity_loggable(
      action: "wallet.updated",
      record: -> { wallet }
    )

    def call
      return result.not_found_failure!(resource: "wallet") unless wallet
      return result.forbidden_failure! if x402_enable_forbidden?
      return result.single_validation_failure!(field: :wallet_id, error_code: "wallet_is_terminated") if wallet.terminated?
      return result.forbidden_failure! if connections_requested? && organization_flag_disabled?(:multi_connection)
      return result.forbidden_failure! if invoice_usage_on_expiration_forbidden?
      return result unless valid_expiration_at?(expiration_at: params[:expiration_at])
      return result unless valid_expiration_change?
      return result unless valid_recurring_transaction_rules?
      return result unless valid_limitations?
      return result unless valid_payment_method?
      return result unless valid_connections?
      return result unless valid_x402?
      return result unless PaymentTerms::ValidateService.new(result, payment_term: params[:payment_term]).valid?

      if billing_entity_param_sent?
        if billing_entity_value_provided? && billing_entity.nil?
          return result.not_found_failure!(resource: "billing_entity")
        end

        wallet.billing_entity = billing_entity
      end

      ActiveRecord::Base.transaction do
        validate_code_change! if code_changing?

        wallet.name = params[:name] if params.key?(:name)
        wallet.code = params[:code] if params[:code]
        wallet.priority = params[:priority] if params[:priority]
        wallet.expiration_at = params[:expiration_at] if params.key?(:expiration_at)
        wallet.purchase_order_number = params[:purchase_order_number] if params.key?(:purchase_order_number)
        wallet.payment_term = params[:payment_term] && PaymentTerm.from_h(params[:payment_term]).to_h if params.key?(:payment_term)
        unless params[:invoice_requires_successful_payment].nil?
          wallet.invoice_requires_successful_payment = ActiveModel::Type::Boolean.new.cast(params[:invoice_requires_successful_payment])
        end
        unless params[:invoice_usage_on_expiration].nil?
          wallet.invoice_usage_on_expiration = ActiveModel::Type::Boolean.new.cast(params[:invoice_usage_on_expiration])
        end
        wallet.x402_enabled = x402_enabled_param unless x402_enabled_param.nil?
        wallet.paid_top_up_min_amount_cents = params[:paid_top_up_min_amount_cents] if params.key?(:paid_top_up_min_amount_cents)
        wallet.paid_top_up_max_amount_cents = params[:paid_top_up_max_amount_cents] if params.key?(:paid_top_up_max_amount_cents)
        if params[:recurring_transaction_rules] && License.premium?
          Wallets::RecurringTransactionRules::UpdateService.call!(wallet:, params: params[:recurring_transaction_rules])
        end

        # NOTE: validate through the .active scope (fresh query) rather than
        # the bare association: the activity-log middleware serializes the
        # wallet BEFORE the update, caching recurring_transaction_rules with
        # their pre-update values — iterating the cached target validated the
        # STALE rule against the freshly assigned min/max bounds (false
        # invalid_recurring_rule) and never the values just written. The scope
        # also skips terminated rules, which must not block the update.
        wallet.recurring_transaction_rules.active.find_each { |rule| validate_rule!(rule:) }

        if params.key?(:applies_to)
          wallet.allowed_fee_types = params[:applies_to][:fee_types] if params[:applies_to].key?(:fee_types)
        end

        if params.key?(:payment_method)
          wallet.payment_method_type = params[:payment_method][:payment_method_type] if params[:payment_method].key?(:payment_method_type)
          wallet.payment_method_id = params[:payment_method][:payment_method_id] if params[:payment_method].key?(:payment_method_id)
        end

        process_billable_metrics if billable_metric_limitations_sent?

        wallet.save!

        update_metadata!

        if needs_refresh?
          wallet.customer.flag_wallets_for_refresh
          Customers::RefreshWalletJob.perform_after_commit(wallet.customer)
        end

        InvoiceCustomSections::AttachToResourceService.call!(resource: wallet, params:)

        BillingObjectConnections::AttachToResourceService.call!(resource: wallet, params:) if connections_requested?
        SendWebhookJob.perform_after_commit("wallet.updated", wallet)
      end

      result.wallet = wallet
      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseService::FailedResult => e
      e.result
    end

    private

    attr_reader :wallet, :params, :partial_metadata

    def validate_rule!(rule:)
      return unless rule.fixed?

      credit_amount = rule.paid_credits
      return if credit_amount.nil? || credit_amount.zero?

      validator = Validators::WalletTransactionAmountLimitsValidator.new(
        result,
        wallet:,
        credits_amount: credit_amount.to_s,
        ignore_validation: rule.ignore_paid_top_up_limits
      )

      unless validator.valid?
        result.single_validation_failure!(field: :recurring_transaction_rules, error_code: "invalid_recurring_rule")
        result.raise_if_error!
      end
    end

    def valid_recurring_transaction_rules?
      Wallets::ValidateRecurringTransactionRulesService.new(result, **params).valid?
    end

    def valid_x402?
      Wallets::ValidateX402Service.new(result, wallet:, **params).valid?
    end

    def x402_enable_forbidden?
      x402_enabled_param == true && !wallet.organization.x402_payments_enabled?
    end

    def x402_enabled_param
      ActiveModel::Type::Boolean.new.cast(params[:x402_enabled])
    end

    def valid_expiration_at?(expiration_at:)
      return true if Validators::ExpirationDateValidator.valid?(expiration_at)

      result.single_validation_failure!(field: :expiration_at, error_code: "invalid_date")
      false
    end

    # Moving the date would leave the usage after the invoiced expiration without an expiration invoice.
    def valid_expiration_change?
      return true unless params.key?(:expiration_at) && wallet.reserved_for_expiration_invoice?

      result.single_validation_failure!(field: :expiration_at, error_code: "expiration_already_invoiced")
      false
    end

    def code_changing?
      params[:code] && params[:code].to_s != wallet.code.to_s
    end

    # Stamped usage can only be paid by a wallet with exactly the stamped code, so neither the current code can be
    # given up nor a stamped one taken. Stamps outlive the flag and renames are rare, so the check and the lock the
    # stamp recompute holds always apply; as an advisory transaction lock it is kept until this transaction commits,
    # after the save.
    def validate_code_change!
      # Same order as invoicing and termination: the wallet row, then the stamp lock, then the customer row. The row is
      # locked without reloading the wallet, which holds the changes assigned so far.
      Wallet.where(id: wallet.id).lock.pick(:id)

      Customers::LockService.call!(customer: wallet.customer, scope: :wallet_stamp) do
        if wallet.code.present? && stamped_code?(wallet.code)
          result.single_validation_failure!(field: :code, error_code: "value_cannot_be_changed")
        elsif stamped_code?(params[:code])
          result.single_validation_failure!(field: :code, error_code: "value_already_exist")
        end
      end

      result.raise_if_error!
    end

    def stamped_code?(code)
      WalletStamp.exists?(customer_id: wallet.customer_id, wallet_code: code.to_s)
    end

    def valid_limitations?
      result.billable_metrics = billable_metrics
      result.billable_metric_identifiers = billable_metric_identifiers
      Wallets::ValidateLimitationsService.new(result, **params).valid?
    end

    def valid_payment_method?
      result.payment_method = payment_method
      PaymentMethods::ValidateService.new(result, **params).valid?
    end

    def valid_connections?
      validator = BillingObjectConnections::ValidateService.new(result, **params)
      return true if validator.valid?

      result.validation_failure!(errors: {connections: validator.error_codes})

      false
    end

    def process_billable_metrics
      # In case of adding new type of limitation in wallet_targets, query from below should use compact to avoid nil values in the array
      existing_wallet_billable_metric_ids = wallet.wallet_targets.pluck(:billable_metric_id)

      billable_metrics.each do |bm|
        next if existing_wallet_billable_metric_ids.include?(bm.id)

        WalletTarget.create!(wallet:, billable_metric: bm, organization_id: wallet.organization_id)
        @wallet_targets_changed = true
      end

      sanitize_wallet_billable_metrics(existing_wallet_billable_metric_ids) if existing_wallet_billable_metric_ids.present?
    end

    def sanitize_wallet_billable_metrics(existing_wallet_billable_metric_ids)
      not_needed_wallet_target_ids = existing_wallet_billable_metric_ids - billable_metrics.pluck(:id)
      not_needed_wallet_target_ids.each do |wallet_billable_metric_id|
        target = WalletTarget.find_by(wallet:, billable_metric_id: wallet_billable_metric_id, organization: wallet.organization)
        next unless target

        target.destroy!
        @wallet_targets_changed = true
      end
    end

    def needs_refresh?
      return true if @wallet_targets_changed
      return true if wallet.saved_change_to_expiration_at? && wallet.organization.feature_flag_enabled?(:top_prio_wallet_stamping)

      (wallet.saved_changes.keys & Wallet::REFRESH_RELEVANT_ATTRIBUTES).any?
    end

    # Billable metric limitations are only processed when the payload explicitly carries the
    # identifiers key: omitting it leaves the existing wallet targets untouched, while sending
    # an empty array still clears them.
    def billable_metric_limitations_sent?
      return false if params[:applies_to].nil?

      params[:applies_to].key?(billable_metric_identifiers_key)
    end

    def billable_metric_identifiers_key
      api_context? ? :billable_metric_codes : :billable_metric_ids
    end

    def billable_metric_identifiers
      return [] if params[:applies_to].blank?

      key = billable_metric_identifiers_key

      return [] if params[:applies_to][key].blank?

      params[:applies_to][key]&.compact&.uniq
    end

    def billable_metrics
      return @billable_metrics if defined?(@billable_metrics)
      return [] if billable_metric_identifiers.blank?

      @billable_metrics = if api_context?
        BillableMetric.where(code: billable_metric_identifiers, organization_id: wallet.organization_id)
      else
        BillableMetric.where(id: billable_metric_identifiers, organization_id: wallet.organization_id)
      end
    end

    def payment_method
      return @payment_method if defined? @payment_method
      return nil if params[:payment_method].blank? || params[:payment_method][:payment_method_id].blank?

      @payment_method = PaymentMethod.find_by(id: params[:payment_method][:payment_method_id], organization_id: wallet.organization_id)
    end

    def update_metadata!
      return unless params.key?(:metadata)

      Metadata::UpdateItemService.call!(owner: wallet, value: params[:metadata], partial: partial_metadata.present?)
    end

    def organization_flag_enabled?(flag)
      wallet.organization.feature_flag_enabled?(flag)
    end

    def organization_flag_disabled?(flag)
      !organization_flag_enabled?(flag)
    end

    def invoice_usage_on_expiration_forbidden?
      ActiveModel::Type::Boolean.new.cast(params[:invoice_usage_on_expiration]) &&
        (!License.premium? || organization_flag_disabled?(:invoice_usage_on_wallet_expiration))
    end

    def connections_requested?
      return true if params[:connections].present?

      Array(params[:recurring_transaction_rules]).any? { |rule| rule[:connections].present? }
    end

    def billing_entity_param_sent?
      params.key?(:billing_entity_id) || params.key?(:billing_entity_code)
    end

    def billing_entity_value_provided?
      params[:billing_entity_id].present? || params[:billing_entity_code].present?
    end

    def billing_entity
      return @billing_entity if defined? @billing_entity

      scope = wallet.customer.organization.billing_entities
      @billing_entity = if params[:billing_entity_id].present?
        scope.find_by(id: params[:billing_entity_id])
      elsif params[:billing_entity_code].present?
        scope.find_by(code: params[:billing_entity_code])
      end
    end
  end
end
