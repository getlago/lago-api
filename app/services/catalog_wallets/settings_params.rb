# frozen_string_literal: true

module CatalogWallets
  module SettingsParams
    include Metadata::ReplaceItemParams

    ATTRIBUTES = %i[
      code name invoice_display_name currency tax_application priority top_up_min_amount_cents top_up_max_amount_cents
    ].freeze
    RELATED_PARAMS = %i[metadata tax_codes scope].freeze

    private

    def unknown_tax_application_failure
      result.single_validation_failure!(
        field: :tax_application,
        error_code: "value_is_invalid",
        meta: {allowed_values: CatalogWalletSettings::TAX_APPLICATIONS.values}
      )
    end

    def known_tax_application?
      CatalogWalletSettings::TAX_APPLICATIONS.value?(params[:tax_application])
    end

    # The field whose value has another shape than its service reads: a metadata object, a list of tax codes.
    def malformed_param
      if malformed_metadata?(params[:metadata])
        :metadata
      elsif !params[:tax_codes].nil? && !(params[:tax_codes].is_a?(Array) && params[:tax_codes].all?(String))
        :tax_codes
      end
    end

    def lock_wallet_for_update!(wallet)
      # Tax deletion locks the tax before the wallets. Take the same order when editing an existing wallet.
      if params[:tax_codes].present?
        wallet.organization.taxes.where(code: params[:tax_codes]).order(:id).lock("FOR SHARE").pluck(:id)
      end
      wallet.lock!
    end

    def update_settings!(wallet, attributes: ATTRIBUTES)
      wallet.assign_attributes(params.slice(*attributes))
      # Related edits date the wallet too, but repeating the same settings sends no event.
      wallet.updated_at = Time.current if RELATED_PARAMS.any? { params.key?(it) }
      wallet.save!
      # Applying taxes reloads the wallet and clears saved_changes.
      changes = wallet.saved_changes.keys - ["updated_at"]
      metadata_changed = replace_metadata!(wallet, params[:metadata]) if params.key?(:metadata)
      taxes_changed, scope_changed = replace_taxes_and_scope!(wallet)
      changes << "metadata" if metadata_changed
      changes << "taxes" if taxes_changed
      changes << "scope" if scope_changed
      changes
    end

    def replace_taxes_and_scope!(wallet)
      taxes = CatalogWallets::ApplyTaxesService.call!(wallet:, tax_codes: params[:tax_codes]) unless params[:tax_codes].nil?
      scope = CatalogWalletSelectors::ReplaceService.call!(wallet:, scope: params[:scope]) unless params[:scope].nil?
      [taxes&.taxes_changed, scope&.scope_changed]
    end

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

    def create_credit_allocations!(**wallet)
      (params[:credit_allocations] || []).each_with_index do |allocation_params, index|
        # A unique violation aborts the transaction: nothing may run SQL between a credit allocation's
        # failure and the rollback.
        CatalogWalletCreditAllocations::CreateService.call!(**wallet, params: allocation_params, emit_events: false)
      rescue BaseService::ValidationFailure => e
        result.fail_with_error!(e.remap(result) { BaseService::ValidationFailure.item_field(:credit_allocations, index, it) }).raise_if_error!
      end
    end
  end
end
