# frozen_string_literal: true

module V2
  # A fee billed from the product catalog: it names the contract, product and
  # rate card it was priced from, not the v1 subscription and charge.
  class FeeSerializer < ModelSerializer
    timestamps :from_datetime, :to_datetime, :succeeded_at, :failed_at, :refunded_at, :created_at,
      :updated_at, :deleted_at

    expandable :applied_taxes, serializer: ::V2::Fees::AppliedTaxSerializer, webhooks: true
    expandable :invoice, serializer: ::V2::InvoiceSerializer
    expandable :product, serializer: ::V2::ProductSerializer
    expandable :product_filter, serializer: ::V2::ProductFilterSerializer
    expandable :rate_card, serializer: ::V2::RateCardSerializer
    expandable :rate, serializer: ::V2::RateCardRateSerializer
    expandable :contract, serializer: ::V2::ContractSerializer
    expandable :customer, serializer: ::V2::CustomerSerializer

    PRELOADS = [
      {pricing_unit_usage: :pricing_unit},
      :true_up_fee,
      :rate_card_rate,
      {product_filter: {values: :billable_metric_filter}},
      {invoice: :customer},
      {contract: :customer},
      {contract_rate_card: :rate_card},
      {billed_product: :product_category}
    ].freeze

    def serialize
      {
        lago_id: model.id,
        lago_invoice_id: model.invoice_id,
        fee_type: model.fee_type,
        lago_customer_id: customer&.id,
        external_customer_id: customer&.external_id,
        lago_contract_id: billed_contract_id,
        external_contract_id: billed_contract&.external_id,
        lago_wallet_id: credit_purchase_entry&.catalog_wallet_id,
        wallet_code: credit_purchase_entry&.catalog_wallet&.code,
        lago_wallet_transaction_id: credit_purchase_entry&.id,
        lago_product_id: product&.id,
        product_code: product&.code,
        lago_product_category_id: product_category&.id,
        product_category_code: product_category&.code,
        lago_product_filter_id: model.product_filter_id,
        product_filter_code: model.product_filter&.code,
        lago_rate_card_id: rate_card&.id,
        rate_card_code: rate_card&.code,
        lago_rate_id: model.rate_card_rate_id,
        rate_code: model.rate_card_rate&.code,
        lago_rate_override_id: model.rate_override_id,
        lago_true_up_parent_fee_id: model.true_up_parent_fee_id,
        lago_true_up_fee_id: model.true_up_fee&.id,
        event_transaction_id: model.pay_in_advance_event_transaction_id,
        display_on_invoice: rate_card&.display_on_invoice,
        product_invoice_display_name: product&.invoice_name,
        product_category_invoice_display_name: product_category&.invoice_name,
        product_filter_invoice_display_name: model.product_filter&.invoice_name,
        filters:,
        billing_timing: model.pay_in_advance? ? "advance" : "arrears",
        grouped_by: model.grouped_by,
        currency: model.amount_currency,
        units: model.units,
        total_aggregated_units: model.total_aggregated_units,
        events_count: model.events_count,
        unit_amount_cents: model.unit_amount_cents,
        # The one precise amount kept: a blended unit price, such as a volume price with a flat
        # fee, is fractional, and unit_amount_cents rounds it.
        precise_unit_amount_cents: model.precise_unit_amount * model.amount.currency.subunit_to_unit,
        amount_cents: model.amount_cents,
        wallet_credits_before_tax_amount_cents: model.wallet_credit_before_tax_amount_cents,
        sub_total_excluding_taxes_amount_cents: model.sub_total_excluding_taxes_amount_cents.round,
        taxes_amount_cents: model.taxes_amount_cents,
        sub_total_including_taxes_amount_cents: model.sub_total_including_taxes_amount_cents.round,
        credit_notes_amount_cents: model.precise_credit_notes_amount_cents.round,
        wallet_credits_after_tax_amount_cents: model.wallet_credit_after_tax_amount_cents,
        total_amount_cents: model.total_after_credits_amount_cents,
        amount_details: ::RateProperties.present(model.amount_details),
        pricing_unit_details:,
        payment_status: model.payment_status
      }
    end

    private

    # Fee#customer goes through the subscription, which a product fee has none of.
    def customer
      model.invoice&.customer || model.contract&.customer
    end

    # A credit purchase fee has no contract of its own: it tops up a wallet of one.
    def billed_contract_id
      model.contract_id || credit_purchase_entry&.catalog_wallet&.contract_id
    end

    def billed_contract
      model.contract || credit_purchase_entry&.catalog_wallet&.contract
    end

    # Reading invoiceable on any other fee type would load its product.
    def credit_purchase_entry
      return @credit_purchase_entry if defined?(@credit_purchase_entry)

      @credit_purchase_entry = model.credit_purchase? ? model.invoiceable : nil
    end

    def product
      return @product if defined?(@product)

      @product = model.product? ? record_or_discarded(model.billed_product, Product, model.invoiceable_id) : nil
    end

    def product_category
      return @product_category if defined?(@product_category)

      @product_category = product && record_or_discarded(product.product_category, ProductCategory, product.product_category_id)
    end

    def rate_card
      return @rate_card if defined?(@rate_card)

      applied = model.contract_rate_card
      @rate_card = applied && record_or_discarded(applied.rate_card, RateCard, applied.rate_card_id)
    end

    # The default scopes hide a discarded catalog record from its association;
    # a fee is a historical record and must still name what it billed.
    def record_or_discarded(record, klass, id)
      record ||= id && klass.with_discarded.find_by(organization_id: model.organization_id, id:)
      record if record&.organization_id == model.organization_id
    end

    # Fees created before filter values were stored fall back to the filter's current values.
    def filters
      if model.properties.key?("product_filter_values")
        model.properties["product_filter_values"]
      else
        model.product_filter&.to_h
      end
    end

    def from_datetime = datetime_property("from_datetime")

    def to_datetime = datetime_property("to_datetime")

    def datetime_property(key)
      model.properties[key]&.to_time&.utc
    end

    def pricing_unit_details
      return if model.pricing_unit_usage.nil?

      ::V2::Fees::PricingUnitDetailsSerializer.new(model.pricing_unit_usage).serialize
    end

    def applied_taxes
      model.applied_taxes.sort_by { [it.created_at, it.id] }
    end

    def rate = model.rate_card_rate
  end
end
