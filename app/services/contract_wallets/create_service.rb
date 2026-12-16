# frozen_string_literal: true

module ContractWallets
  class CreateService < BaseService
    include CatalogWallets::SettingsParams

    Result = BaseResult[:contract_wallet]

    activity_loggable(
      action: "contract_wallet.created",
      record: -> { result.contract_wallet }
    )

    def initialize(contract:, params:)
      @contract = contract
      @params = params.to_h.with_indifferent_access
      super
    end

    def call
      return result.not_found_failure!(resource: "contract") unless contract

      if (field = malformed_param)
        return result.single_validation_failure!(field:, error_code: "value_is_invalid")
      end

      if (field = malformed_credit_allocation)
        return result.single_validation_failure!(field:, error_code: "value_is_invalid")
      end

      return unknown_tax_application_failure unless params[:tax_application].nil? || known_tax_application?

      # Locked so the status check holds: the clock may end the contract meanwhile.
      # Unlike FOR UPDATE, it lets rows that reference the contract be inserted meanwhile.
      # requires_new so a failure rolls back this block even inside a caller's transaction.
      contract.with_lock("FOR NO KEY UPDATE", requires_new: true) do
        return result.forbidden_failure!(code: "contract_not_live") unless Contract::LIVE_STATUSES.include?(contract.status)

        contract_wallet = contract.wallets.create!(
          organization:,
          customer: contract.customer,
          **params.slice(*ATTRIBUTES).compact.symbolize_keys
        )

        replace_metadata!(contract_wallet, params[:metadata]) unless params[:metadata].nil?
        replace_taxes_and_scope!(contract_wallet)
        create_credit_allocations!(contract_wallet)

        result.contract_wallet = contract_wallet
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue ActiveRecord::RecordNotUnique => e
      unique_index_failure!(e, "index_catalog_wallets_on_contract_id_and_code" => :code)
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e.result.error)
    end

    private

    attr_reader :contract, :params

    delegate :organization, to: :contract

    def malformed_credit_allocation
      allocations = params[:credit_allocations]

      if allocations.nil?
        nil
      elsif !allocations.is_a?(Array)
        :credit_allocations
      elsif (index = allocations.index { !it.is_a?(Hash) })
        BaseService::ValidationFailure.item_field(:credit_allocations, index, :base)
      end
    end

    def create_credit_allocations!(contract_wallet)
      (params[:credit_allocations] || []).each_with_index do |allocation_params, index|
        # A unique violation aborts the transaction: nothing may run SQL between a credit allocation's
        # failure and the rollback.
        CatalogWalletCreditAllocations::CreateService.call!(catalog_wallet: contract_wallet, params: allocation_params, emit_events: false)
      rescue BaseService::ValidationFailure => e
        result.fail_with_error!(e.remap(result) { BaseService::ValidationFailure.item_field(:credit_allocations, index, it) }).raise_if_error!
      end
    end
  end
end
