# frozen_string_literal: true

module ContractWallets
  class TopUpService < BaseService
    include Metadata::ReplaceItemParams

    Result = BaseResult[:wallet_transaction, :replayed]

    MAX_EXTERNAL_ID_LENGTH = 255
    BOOLEANS = CatalogWalletCreditAllocations::ValidateParamsService::BOOLEANS

    def initialize(contract_wallet:, params:)
      @contract_wallet = contract_wallet
      @params = params.to_h.with_indifferent_access
      super
    end

    def call
      result.replayed = false

      if missing_external_id?
        return result.single_validation_failure!(field: :external_id, error_code: "value_is_mandatory")
      end
      return invalid_failure(:external_id) unless external_id.is_a?(String)
      if external_id.length > MAX_EXTERNAL_ID_LENGTH
        return result.single_validation_failure!(
          field: :external_id, error_code: "value_is_too_long", meta: {max_length: MAX_EXTERNAL_ID_LENGTH}
        )
      end

      parsed = CatalogWallets::ParseAmountService.call(
        amount: params[:credit_amount],
        currency: contract_wallet.currency,
        field: :credit_amount
      )
      return result.fail_with_error!(parsed.error) unless parsed.success?

      @credit_amount_cents = parsed.amount_cents

      return invalid_failure(:purchase_amount_cents) unless valid_purchase_amount?
      return invalid_failure(:priority, meta: {min: 1, max: CatalogWalletSettings::LOWEST_PRIORITY}) unless valid_priority?
      return invalid_failure(:ignore_top_up_limits) unless valid_boolean?(:ignore_top_up_limits)
      return invalid_failure(:invoice_requires_successful_payment) unless valid_boolean?(:invoice_requires_successful_payment)
      return invalid_failure(:metadata) if malformed_metadata?(metadata)

      # Same lock order as Contracts::TerminateService and CatalogWallets::Ledger: contract, customer, wallet.
      # requires_new so a failure rolls back this block even inside a caller's transaction.
      contract.with_lock("FOR NO KEY UPDATE", requires_new: true) do
        Customers::LockService.call(customer_id: contract_wallet.customer_id, scope: :catalog_wallet) do
          contract_wallet.lock!("FOR NO KEY UPDATE")
          next result.not_found_failure!(resource: "contract_wallet") if contract_wallet.discarded?

          # Before the status and limit checks, so a retry gets its entry back after either has changed.
          if (earlier = contract_wallet.transactions.find_by(external_id:))
            unless earlier.inbound? && earlier.top_up?
              next result.single_validation_failure!(field: :external_id, error_code: "value_already_exists")
            end

            if earlier.request_digest != request_digest
              next result.single_validation_failure!(field: :external_id, error_code: "value_already_exists")
            end

            result.wallet_transaction = earlier
            result.replayed = true
            next
          end

          next result.forbidden_failure!(code: "contract_not_active") unless contract.open_for_wallet_credit?

          unless ignore_top_up_limits?
            next below_minimum_failure if below_minimum?
            next above_maximum_failure if above_maximum?
          end

          wallet_transaction = create_wallet_transaction
          replace_metadata!(wallet_transaction, metadata) unless metadata.nil?

          if free?
            CatalogWallets::Ledger::SettleService.call!(wallet_transaction:, new_entry: true)
          else
            Invoices::CreateCreditPurchaseService.call!(wallet_transaction:)
            CatalogWallets::TransactionWebhooks.enqueue_after_commit("contract_wallet_transaction.created", wallet_transaction)
          end

          result.wallet_transaction = wallet_transaction.reload
        end
      end

      result
    rescue BaseLockService::FailedToAcquireLock => e
      result.lock_acquisition_failure!(message: e.message, error: e)
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue ActiveRecord::RecordNotUnique => e
      # Not unique_index_failure!, whose value_already_exist differs from what a sequential retry answers.
      if violated_unique_index(e) == "index_catalog_wallet_transactions_on_wallet_and_external_id"
        result.single_validation_failure!(field: :external_id, error_code: "value_already_exists")
      else
        raise
      end
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e.result.error)
    end

    private

    attr_reader :contract_wallet, :params, :credit_amount_cents

    delegate :contract, :organization, to: :contract_wallet

    def external_id
      params[:external_id]
    end

    def missing_external_id?
      external_id.nil? || (external_id.is_a?(String) && external_id.blank?)
    end

    def request_digest
      @request_digest ||= Digest::SHA256.hexdigest(
        {
          credit_amount_cents:,
          purchase_amount_cents:,
          priority:,
          ignore_top_up_limits: ignore_top_up_limits?,
          metadata: sorted_metadata,
          **digested_payment_setting
        }.to_json
      )
    end

    # Empty unless it changes the top-up, so that a retry still matches a digest stored before this field was read.
    def digested_payment_setting
      if !free? && invoice_requires_successful_payment?
        {invoice_requires_successful_payment: true}
      else
        {}
      end
    end

    def metadata
      params[:metadata]
    end

    # So that the same metadata in another key order is the same request.
    def sorted_metadata
      metadata&.sort_by { |key, _| key.to_s }&.to_h
    end

    def purchase_amount_cents
      params.fetch(:purchase_amount_cents, 0)
    end

    def free?
      purchase_amount_cents.zero?
    end

    def priority
      params[:priority].nil? ? CatalogWalletSettings::LOWEST_PRIORITY : params[:priority]
    end

    def ignore_top_up_limits?
      BOOLEANS[params[:ignore_top_up_limits]] == true
    end

    def invoice_requires_successful_payment?
      BOOLEANS[params[:invoice_requires_successful_payment]] == true
    end

    def valid_purchase_amount?
      purchase_amount_cents.is_a?(Integer) &&
        purchase_amount_cents.between?(0, CatalogWallets::ParseAmountService::BIGINT_MAX)
    end

    def valid_priority?
      priority.is_a?(Integer) && priority.between?(1, CatalogWalletSettings::LOWEST_PRIORITY)
    end

    def valid_boolean?(field)
      params[field].nil? || BOOLEANS.key?(params[field])
    end

    def below_minimum?
      contract_wallet.top_up_min_amount_cents.present? && purchase_amount_cents < contract_wallet.top_up_min_amount_cents
    end

    def above_maximum?
      contract_wallet.top_up_max_amount_cents.present? && purchase_amount_cents > contract_wallet.top_up_max_amount_cents
    end

    def invalid_failure(field, meta: {})
      result.single_validation_failure!(field:, error_code: "value_is_invalid", meta:)
    end

    def below_minimum_failure
      result.single_validation_failure!(
        field: :purchase_amount_cents,
        error_code: "amount_below_minimum",
        meta: {min: contract_wallet.top_up_min_amount_cents}
      )
    end

    def above_maximum_failure
      result.single_validation_failure!(
        field: :purchase_amount_cents,
        error_code: "amount_above_maximum",
        meta: {max: contract_wallet.top_up_max_amount_cents}
      )
    end

    def create_wallet_transaction
      contract_wallet.transactions.create!(
        organization:,
        external_id:,
        request_digest:,
        direction: :inbound,
        status: :pending,
        reason: :top_up,
        credit_amount_cents:,
        purchase_amount_cents:,
        priority:,
        remaining_credit_amount_cents: 0,
        # A free top-up has no invoice, so the setting does not apply to it.
        invoice_requires_successful_payment: free? ? nil : invoice_requires_successful_payment?
      )
    end
  end
end
