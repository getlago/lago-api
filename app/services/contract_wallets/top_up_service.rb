# frozen_string_literal: true

module ContractWallets
  class TopUpService < BaseService
    Result = BaseResult[:wallet_transaction, :replayed]

    IDEMPOTENCY_KEY = /\A[\x20-\x7E]{16,128}\z/

    def initialize(contract_wallet:, params:)
      @contract_wallet = contract_wallet
      @params = params.to_h.with_indifferent_access
      super
    end

    def call
      result.replayed = false

      if missing_idempotency_key?
        return result.single_validation_failure!(field: :idempotency_key, error_code: "value_is_mandatory")
      end
      return invalid_failure(:idempotency_key) unless valid_idempotency_key?

      parsed = CatalogWallets::ParseAmountService.call(
        amount: params[:credit_amount],
        currency: contract_wallet.currency,
        field: :credit_amount
      )
      return result.fail_with_error!(parsed.error) unless parsed.success?

      @credit_amount_cents = parsed.amount_cents

      return invalid_failure(:purchase_amount_cents) unless valid_purchase_amount?
      return invalid_failure(:priority, meta: {min: 1, max: CatalogWalletSettings::LOWEST_PRIORITY}) unless valid_priority?
      return invalid_failure(:ignore_top_up_limits) unless valid_ignore_top_up_limits?

      # Same lock order as Contracts::TerminateService and CatalogWallets::Ledger: contract, customer, wallet.
      contract.with_lock("FOR NO KEY UPDATE") do
        Customers::LockService.call(customer_id: contract_wallet.customer_id, scope: :catalog_wallet) do
          contract_wallet.lock!("FOR NO KEY UPDATE")
          next result.not_found_failure!(resource: "contract_wallet") if contract_wallet.discarded?

          # Before the status and limit checks, so a retry gets its entry back after either has changed.
          if (earlier = contract_wallet.transactions.find_by(idempotency_key:))
            unless earlier.inbound? && earlier.top_up?
              next result.single_validation_failure!(field: :idempotency_key, error_code: "already_exists")
            end

            if earlier.request_digest != request_digest
              next result.single_validation_failure!(field: :idempotency_key, error_code: "used_for_another_request")
            end

            result.wallet_transaction = earlier
            result.replayed = true
            next
          end

          next result.forbidden_failure!(code: "contract_not_active") unless Contract::BILLABLE_STATUSES.include?(contract.status)

          unless ignore_top_up_limits?
            next below_minimum_failure if below_minimum?
            next above_maximum_failure if above_maximum?
          end

          wallet_transaction = create_wallet_transaction

          if free?
            CatalogWallets::Ledger::SettleService.call!(wallet_transaction:)
          else
            Invoices::CreateCreditPurchaseService.call!(wallet_transaction:)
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
      unique_index_failure!(e, "index_catalog_wallet_transactions_on_wallet_and_idempotency_key" => :idempotency_key)
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e.result.error)
    end

    private

    attr_reader :contract_wallet, :params, :credit_amount_cents

    delegate :contract, :organization, to: :contract_wallet

    def idempotency_key
      params[:idempotency_key]
    end

    def missing_idempotency_key?
      idempotency_key.nil? || (idempotency_key.is_a?(String) && idempotency_key.blank?)
    end

    def valid_idempotency_key?
      idempotency_key.is_a?(String) && IDEMPOTENCY_KEY.match?(idempotency_key)
    end

    def request_digest
      @request_digest ||= Digest::SHA256.hexdigest(
        {credit_amount_cents:, purchase_amount_cents:, priority:, ignore_top_up_limits: ignore_top_up_limits?}.to_json
      )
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
      params[:ignore_top_up_limits] == true
    end

    def valid_purchase_amount?
      purchase_amount_cents.is_a?(Integer) &&
        purchase_amount_cents.between?(0, CatalogWallets::ParseAmountService::BIGINT_MAX)
    end

    def valid_priority?
      priority.is_a?(Integer) && priority.between?(1, CatalogWalletSettings::LOWEST_PRIORITY)
    end

    def valid_ignore_top_up_limits?
      [nil, true, false].include?(params[:ignore_top_up_limits])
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
        idempotency_key:,
        request_digest:,
        direction: :inbound,
        status: :pending,
        reason: :top_up,
        credit_amount_cents:,
        purchase_amount_cents:,
        priority:,
        remaining_credit_amount_cents: 0,
        # A paid top-up waits for its payment; a free one has no payment to wait for.
        invoice_requires_successful_payment: free? ? nil : true
      )
    end
  end
end
