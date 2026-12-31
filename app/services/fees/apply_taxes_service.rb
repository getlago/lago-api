# frozen_string_literal: true

module Fees
  class ApplyTaxesService < BaseService
    Result = BaseResult[:applied_taxes]

    # A caller billing a batch passes the contract and plan whose taxes it preloaded.
    def initialize(fee:, tax_codes: nil, customer: nil, plan: nil, contract: nil, charge_taxes_cache: nil)
      @fee = fee
      @tax_codes = tax_codes
      @customer = customer || fee.invoice&.customer || fee.subscription.customer
      @plan = plan || fee.subscription&.plan
      @contract = contract
      @charge_taxes_cache = charge_taxes_cache

      super
    end

    def call
      result.applied_taxes = []
      return result if fee.applied_taxes.any?

      applied_taxes_amount_cents = 0
      applied_precise_taxes_amount_cents = 0.to_d
      applied_taxes_rate = 0

      applicable_taxes.each do |tax|
        applied_tax = Fee::AppliedTax.new(
          organization_id: fee.organization_id,
          fee:,
          tax:,
          tax_description: tax.description,
          tax_code: tax.code,
          tax_name: tax.name,
          tax_rate: tax.rate,
          amount_currency: fee.amount_currency
        )
        fee.applied_taxes << applied_tax

        tax_amount_cents = (fee.sub_total_excluding_taxes_amount_cents * tax.rate).fdiv(100)
        tax_precise_amount_cents = (fee.sub_total_excluding_taxes_precise_amount_cents * tax.rate).fdiv(100.to_d)

        applied_tax.amount_cents = tax_amount_cents.round
        applied_tax.precise_amount_cents = tax_precise_amount_cents
        applied_tax.save! if fee.persisted?

        applied_taxes_amount_cents += tax_amount_cents
        applied_precise_taxes_amount_cents += tax_precise_amount_cents
        applied_taxes_rate += tax.rate

        result.applied_taxes << applied_tax
      end

      fee.taxes_amount_cents = applied_taxes_amount_cents.round
      fee.taxes_precise_amount_cents = applied_precise_taxes_amount_cents
      fee.taxes_rate = applied_taxes_rate

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    attr_reader :fee, :tax_codes, :customer, :plan, :contract, :charge_taxes_cache

    def applicable_taxes
      return customer.organization.taxes.where(code: tax_codes) if tax_codes

      if charge_taxes_cache && fee.charge? && fee.charge_id
        # The cache is shared only by fees for the same customer and plan.
        charge_taxes_cache[fee.charge_id] ||= resolve_applicable_taxes.to_a
      else
        resolve_applicable_taxes
      end
    end

    def resolve_applicable_taxes
      return product_taxes if fee.product?
      return purchase_taxes if fee.credit_purchase?
      return fee.add_on.taxes if fee.add_on? && fee.add_on.taxes.any?
      return fee.charge.taxes if fee.charge? && fee.charge.taxes.any?
      return fee.fixed_charge.taxes if fee.fixed_charge? && fee.fixed_charge.taxes.any?
      return fee.invoiceable.taxes if fee.commitment? && fee.invoiceable.taxes.any?
      if (fee.charge? || fee.subscription? || fee.commitment? || fee.fixed_charge?) && plan.taxes.any?
        return plan.taxes
      end
      return customer.taxes if customer.taxes.any?

      # billing_entity.taxes - are the default taxes applied on the billing entity
      billing_entity_taxes(customer.billing_entity_id)
    end

    def product_taxes
      rate_card_taxes = fee.rate_card_rate.rate_card.taxes.to_a

      if rate_card_taxes.any?
        rate_card_taxes
      else
        catalog_fallback_taxes(contract || fee.contract)
      end
    end

    def purchase_taxes
      wallet = fee.invoiceable.catalog_wallet
      return Tax.none if wallet.tax_on_consumption?

      if wallet.taxes.any?
        wallet.taxes
      else
        catalog_fallback_taxes(contract || wallet.contract)
      end
    end

    # A contract's own taxes come before its plan's, which only a contract that follows its plan takes.
    def catalog_fallback_taxes(contract)
      contract_taxes = contract&.taxes.to_a
      return contract_taxes if contract_taxes.any?

      catalog_plan = plan || contract&.synced_plan
      return catalog_plan.taxes if catalog_plan&.taxes&.any?

      if customer.taxes.any?
        customer.taxes
      else
        (preloaded_product_entity_taxes if fee.product?) || billing_entity_taxes(fee.billing_entity_id)
      end
    end

    def preloaded_product_entity_taxes
      return unless fee.association(:billing_entity).loaded?

      entity = fee.billing_entity
      if entity && entity.id == fee.billing_entity_id && entity.association(:taxes).loaded?
        entity.taxes
      end
    end

    def billing_entity_taxes(billing_entity_id)
      Tax.joins(:billing_entities_taxes).where(billing_entities_taxes: {billing_entity_id:})
    end
  end
end
