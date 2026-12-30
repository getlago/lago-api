# frozen_string_literal: true

module CatalogWalletCreditAllocations
  class ValidateParamsService < BaseService
    Result = BaseResult[:attributes]

    BILLING_CYCLE_FIELDS = %i[product_code product_filter_code billing_cycles].freeze
    ONGOING_BALANCE_FIELDS = %i[threshold_credits purchase_amount_cents invoice_requires_successful_payment].freeze
    INTEGER_FORMAT = /\A[+-]?\d+\z/
    MAX_INTEGER = 2_147_483_647
    BOOLEANS = {true => true, false => false, "true" => true, "false" => false}.freeze

    def initialize(wallet:, params:, credit_allocation: nil)
      @wallet = wallet
      @params = params.to_h.with_indifferent_access
      @credit_allocation = credit_allocation
      super
    end

    def call
      errors = shape_errors
      return result.validation_failure!(errors:, meta: shape_meta(errors)) if errors.any?

      amounts = amount_attributes
      source = (create? && billing_cycle?) ? source_attributes : {}

      result.attributes = identity_attributes.merge(plain_attributes, amounts, source)
      result
    rescue BaseService::FailedResult
      result
    end

    private

    attr_reader :wallet, :params, :credit_allocation

    delegate :organization, to: :wallet

    def create?
      credit_allocation.nil?
    end

    def trigger
      create? ? params[:trigger] : credit_allocation.trigger
    end

    def billing_cycle?
      trigger == CreditAllocationRule::TRIGGERS[:billing_cycle]
    end

    def ongoing_balance?
      trigger == CreditAllocationRule::TRIGGERS[:ongoing_balance]
    end

    def sent?(field)
      create? || params.key?(field)
    end

    def shape_errors
      errors = create? ? {code: string_error(:code), trigger: trigger_error} : {}
      errors[:code] = string_error(:code) if plan_rename?
      errors[:priority] = integer_error(:priority, required: true)
      errors[:credit_amount] = presence_error(:credit_amount)
      errors.merge!(trigger_errors)

      errors.compact.transform_values { [it] }
    end

    def shape_meta(errors)
      if errors[:trigger] == ["value_is_invalid"]
        {trigger: {allowed_values: CreditAllocationRule::TRIGGERS.values}}
      else
        {}
      end
    end

    def trigger_errors
      if billing_cycle?
        billing_cycle_errors
      elsif ongoing_balance?
        ongoing_balance_errors
      else
        {}
      end
    end

    def billing_cycle_errors
      errors = not_supported_errors(ONGOING_BALANCE_FIELDS)
      errors[:billing_cycles] = integer_error(:billing_cycles, required: false)
      if create?
        errors[:product_code] = string_error(:product_code)
        errors[:product_filter_code] = optional_string_error(:product_filter_code)
      end
      errors
    end

    def ongoing_balance_errors
      errors = not_supported_errors(BILLING_CYCLE_FIELDS)
      errors[:threshold_credits] = presence_error(:threshold_credits)
      errors[:purchase_amount_cents] = integer_error(:purchase_amount_cents, required: true, max: CatalogWallets::ParseAmountService::BIGINT_MAX)
      errors[:invoice_requires_successful_payment] = boolean_error(:invoice_requires_successful_payment)
      errors
    end

    def not_supported_errors(fields)
      fields.index_with { "not_supported" unless params[it].nil? }
    end

    def presence_error(field)
      "value_is_mandatory" if sent?(field) && params[field].nil?
    end

    def trigger_error
      if params[:trigger].nil?
        "value_is_mandatory"
      elsif !CreditAllocationRule::TRIGGERS.value?(params[:trigger])
        "value_is_invalid"
      end
    end

    def string_error(field)
      if params[field].nil? || params[field] == ""
        "value_is_mandatory"
      elsif !params[field].is_a?(String)
        "value_is_invalid"
      end
    end

    def optional_string_error(field)
      "value_is_invalid" unless params[field].nil? || params[field].is_a?(String)
    end

    def integer_error(field, required:, max: MAX_INTEGER)
      if params[field].nil?
        presence_error(field) if required
      elsif (value = integer_value(params[field])).nil? || value.abs > max
        "value_is_invalid"
      end
    end

    def boolean_error(field)
      if params[field].nil?
        presence_error(field)
      elsif !BOOLEANS.key?(params[field])
        "value_is_invalid"
      end
    end

    def integer_value(value)
      if value.is_a?(Integer)
        value
      elsif value.is_a?(String) && value.match?(INTEGER_FORMAT)
        Integer(value, 10)
      end
    end

    def cast(field)
      (field == :invoice_requires_successful_payment) ? BOOLEANS[params[field]] : integer_value(params[field])
    end

    def amount_attributes
      amounts = {}
      amounts[:credit_amount_cents] = parse_amount!(:credit_amount, allow_zero: false) if sent?(:credit_amount)
      if ongoing_balance? && sent?(:threshold_credits)
        amounts[:threshold_amount_cents] = parse_amount!(:threshold_credits, allow_zero: true)
      end
      amounts
    end

    def parse_amount!(field, allow_zero:)
      parse_result = CatalogWallets::ParseAmountService.call(amount: params[field], currency: wallet.currency, field:, allow_zero:)
      if parse_result.success?
        parse_result.amount_cents
      else
        result.fail_with_error!(parse_result.error).raise_if_error!
      end
    end

    def source_attributes
      product = organization.products.find_by(code: params[:product_code]) || refuse!(:product_code, "product_not_found")
      product_filter = find_product_filter(product)

      if slice_priced?(product, product_filter)
        {product_id: product_filter ? nil : product.id, product_filter_id: product_filter&.id}
      elsif product_filter
        refuse!(:product_filter_code, "product_filter_not_priced")
      else
        refuse!(:product_code, "product_not_priced")
      end
    end

    def find_product_filter(product)
      return if params[:product_filter_code].nil?

      organization.product_filters.find_by(product_id: product.id, code: params[:product_filter_code]) ||
        refuse!(:product_filter_code, "product_filter_not_found")
    end

    def slice_priced?(product, product_filter)
      if wallet.is_a?(PlanWallet)
        # Serializes with PlanRateCards::DestroyService, which locks the card it removes
        wallet.catalog_plan.applied_rate_cards.for_slice(product.id, product_filter&.id).priced.lock("FOR SHARE OF plan_rate_cards").exists?
      else
        wallet.contract.applied_rate_cards.for_slice(product.id, product_filter&.id).priced.exists?
      end
    end

    def plan_rename?
      !create? && wallet.is_a?(PlanWallet) && params.key?(:code)
    end

    def identity_attributes
      if create?
        {code: params[:code], trigger:}
      elsif plan_rename?
        {code: params[:code]}
      else
        {}
      end
    end

    def plain_attributes
      fields = billing_cycle? ? %i[priority billing_cycles] : %i[priority purchase_amount_cents invoice_requires_successful_payment]
      fields.select { sent?(it) }.index_with { cast(it) }
    end

    def refuse!(field, error_code)
      result.single_validation_failure!(field:, error_code:).raise_if_error!
    end
  end
end
