# frozen_string_literal: true

module ContractWallets
  class TopUpService < BaseService
    include Metadata::ReplaceItemParams

    Result = BaseResult[:wallet_transaction, :replayed]

    def initialize(contract_wallet:, params:)
      @contract_wallet = contract_wallet
      @params = params.to_h.with_indifferent_access
      super
    end

    def call
      result.replayed = false

      parsed = CatalogWallets::ParseAmountService.call(
        amount: params[:credit_amount],
        currency: contract_wallet.currency,
        field: :credit_amount
      )
      return result.fail_with_error!(parsed.error) unless parsed.success?

      return invalid_failure(:purchase_amount_cents) unless valid_purchase_amount?
      return invalid_failure(:priority, meta: {min: 1, max: CatalogWalletSettings::LOWEST_PRIORITY}) unless valid_priority?
      return invalid_failure(:ignore_top_up_limits) unless valid_ignore_top_up_limits?
      return invalid_failure(:metadata) if malformed_metadata?(metadata)

      # Same lock order as Contracts::TerminateService and CatalogWallets::Ledger: contract, customer, wallet.
      # requires_new so a failure rolls back this block even inside a caller's transaction.
      contract.with_lock("FOR NO KEY UPDATE", requires_new: true) do
        Customers::LockService.call(customer_id: contract_wallet.customer_id, scope: :catalog_wallet) do
          contract_wallet.lock!("FOR NO KEY UPDATE")
          next result.not_found_failure!(resource: "contract_wallet") if contract_wallet.discarded?

          next result.forbidden_failure!(code: "contract_not_active") unless contract_open?

          unless ignore_top_up_limits?
            next below_minimum_failure if below_minimum?
            next above_maximum_failure if above_maximum?
          end

          wallet_transaction = create_wallet_transaction(credit_amount_cents: parsed.amount_cents)
          replace_metadata!(wallet_transaction, metadata) unless metadata.nil?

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
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e.result.error)
    end

    private

    attr_reader :contract_wallet, :params

    delegate :contract, :organization, to: :contract_wallet

    # The clock terminates an ended contract every few minutes: its end date counts before that.
    def contract_open?
      Contract::BILLABLE_STATUSES.include?(contract.status) &&
        (contract.billing_ends_at.nil? || contract.billing_ends_at > Time.current)
    end

    def metadata
      params[:metadata]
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

    def create_wallet_transaction(credit_amount_cents:)
      contract_wallet.transactions.create!(
        organization:,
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
