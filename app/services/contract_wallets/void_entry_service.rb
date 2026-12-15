# frozen_string_literal: true

module ContractWallets
  class VoidEntryService < BaseService
    Result = BaseResult[:wallet_transaction, :replayed]

    MAX_EXTERNAL_ID_LENGTH = 255

    def initialize(contract_wallet:, wallet_transaction:, params:)
      @contract_wallet = contract_wallet
      @entry = wallet_transaction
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

      if params.key?(:credit_amount)
        parsed = CatalogWallets::ParseAmountService.call(
          amount: params[:credit_amount], currency: contract_wallet.currency, field: :credit_amount
        )
        return result.fail_with_error!(parsed.error) unless parsed.success?

        @credit_amount_cents = parsed.amount_cents
      end

      # The ledger's lock, held around the read of what the entry has left and the debit, as v1 sizes a whole void.
      ActiveRecord::Base.transaction(requires_new: true) do
        Customers::LockService.call(customer_id: contract_wallet.customer_id, scope: :catalog_wallet) do
          contract_wallet.lock!("FOR NO KEY UPDATE")
          next result.not_found_failure!(resource: "contract_wallet") if contract_wallet.discarded?

          # Before the entry checks, so a retry gets its void back once the entry has nothing left.
          if (earlier = contract_wallet.transactions.find_by(external_id:))
            next replay(earlier)
          end

          next result.forbidden_failure!(code: "wallet_terminated") if contract_wallet.terminated_at?

          entry.reload
          next result.forbidden_failure!(code: "wallet_transaction_not_spendable") unless entry.inbound? && entry.settled?
          # Only a whole void can find nothing to take; an amount above what is left is the ledger's 422.
          if credit_amount_cents.nil? && !entry.remaining_credit_amount_cents.positive?
            next result.forbidden_failure!(code: "wallet_transaction_empty")
          end

          # An amount above what is left is refused by the ledger, under the same lock.
          amount_cents = credit_amount_cents || entry.remaining_credit_amount_cents
          result.wallet_transaction = CatalogWallets::Ledger::DebitService.call!(
            wallet: contract_wallet,
            reason: :void,
            consumptions: [{inbound_transaction: entry, credit_amount_cents: amount_cents}],
            external_id:,
            request_digest:
          ).wallet_transaction
        end
      end

      result
    rescue BaseLockService::FailedToAcquireLock => e
      result.lock_acquisition_failure!(message: e.message, error: e)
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

    attr_reader :contract_wallet, :entry, :params, :credit_amount_cents

    def replay(earlier)
      # The digest names the entry, so no top-up or other void under this external id can match it.
      unless earlier.request_digest == request_digest
        return result.single_validation_failure!(field: :external_id, error_code: "value_already_exists")
      end

      result.wallet_transaction = earlier
      result.replayed = true
    end

    def external_id
      params[:external_id]
    end

    def missing_external_id?
      external_id.nil? || (external_id.is_a?(String) && external_id.blank?)
    end

    # The request, not the amount it came to: a whole void retried once the entry is empty is still the same request.
    def request_digest
      @request_digest ||= Digest::SHA256.hexdigest({wallet_transaction_id: entry.id, credit_amount_cents:}.to_json)
    end

    def invalid_failure(field)
      result.single_validation_failure!(field:, error_code: "value_is_invalid")
    end
  end
end
