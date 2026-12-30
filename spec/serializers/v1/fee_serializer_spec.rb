# frozen_string_literal: true

require "rails_helper"

RSpec.describe ::V1::FeeSerializer do
  subject(:serializer) { described_class.new(fee, root_name: "fee", includes: inclusion) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:billable_metric) { create_default(:billable_metric) }
  let_it_be(:customer) { create_default(:customer) }
  let_it_be(:plan) { create_default(:plan) }
  let_it_be(:invoice) { create_default(:invoice) }
  let(:charge) do
    create(:standard_charge, properties: {
      "amount" => "100",
      "presentation_group_keys" => [
        {"value" => "department", "options" => {"display_in_invoice" => true}},
        {"value" => "region", "options" => {"display_in_invoice" => false}}
      ]
    })
  end
  let(:fee) do
    create(
      :charge_fee,
      charge:,
      properties: {
        from_datetime: Time.current,
        to_datetime: Time.current,
        charges_from_datetime: Time.current,
        charges_to_datetime: Time.current
      },
      presentation_breakdowns: [
        build(:presentation_breakdown),
        build(:presentation_breakdown, presentation_by: {"region" => "us"})
      ]
    )
  end

  let(:inclusion) { [] }
  let(:result) { JSON.parse(serializer.to_json) }

  it "serializes the fee" do
    expect(result["fee"]).to eq(
      "lago_id" => fee.id,
      "lago_charge_id" => fee.charge_id,
      "lago_charge_filter_id" => fee.charge_filter_id,
      "lago_fixed_charge_id" => nil,
      "lago_invoice_id" => fee.invoice_id,
      "lago_original_fee_id" => nil,
      "lago_true_up_fee_id" => fee.true_up_fee&.id,
      "lago_true_up_parent_fee_id" => fee.true_up_parent_fee_id,
      "lago_subscription_id" => fee.subscription_id,
      "external_subscription_id" => fee.subscription&.external_id,
      "lago_customer_id" => fee.customer&.id,
      "external_customer_id" => fee.customer&.external_id,
      "amount_cents" => fee.amount_cents,
      "amount_currency" => fee.amount_currency,
      "taxes_amount_cents" => fee.taxes_amount_cents,
      "taxes_rate" => fee.taxes_rate,
      "total_aggregated_units" => fee.total_aggregated_units.to_s,
      "total_amount_cents" => fee.total_amount_cents,
      "total_amount_currency" => fee.amount_currency,
      "precise_amount" => fee.precise_amount_cents.fdiv(100.to_d).to_s,
      "taxes_precise_amount" => fee.taxes_precise_amount_cents.fdiv(100.to_d).to_s,
      "precise_total_amount" => fee.precise_total_amount_cents.fdiv(100.to_d).to_s,
      "units" => fee.units.to_s,
      "description" => fee.description,
      "precise_unit_amount" => fee.precise_unit_amount.to_s,
      "precise_coupons_amount_cents" => fee.precise_coupons_amount_cents.to_s,
      "progressive_billing_credit_amount_cents" => 0,
      "sub_total_excluding_taxes_amount_cents" => fee.sub_total_excluding_taxes_amount_cents.round,
      "sub_total_excluding_taxes_precise_amount_cents" => fee.sub_total_excluding_taxes_precise_amount_cents.to_s,
      "pay_in_advance" => fee.subscription.plan.pay_in_advance,
      "invoiceable" => true,
      "events_count" => fee.events_count,
      "payment_status" => fee.payment_status,
      "created_at" => fee.created_at&.iso8601,
      "succeeded_at" => fee.succeeded_at&.iso8601,
      "failed_at" => fee.failed_at&.iso8601,
      "refunded_at" => fee.refunded_at&.iso8601,
      "amount_details" => fee.amount_details,
      "self_billed" => fee.invoice.self_billed,
      "pricing_unit_details" => nil,
      "presentation_breakdowns" => [{"presentation_by" => {"department" => "engineering"}, "units" => BigDecimal(60).to_s}],
      "item" => {
        "type" => fee.fee_type,
        "code" => fee.item_code,
        "name" => fee.item_name,
        "description" => fee.item_description,
        "invoice_display_name" => fee.invoice_name,
        "filter_invoice_display_name" => fee.charge_filter&.display_name,
        "filters" => nil,
        "lago_item_id" => fee.item_id,
        "item_type" => fee.item_type,
        "grouped_by" => fee.grouped_by
      },
      "from_date" => fee.date_boundaries[:from_date],
      "to_date" => fee.date_boundaries[:to_date]
    )

    expect(result["fee"]["from_date"]).not_to be_nil
    expect(result["fee"]["to_date"]).not_to be_nil
  end

  context "when a progressive billing credit was applied to the fee" do
    let(:fee) do
      create(
        :charge_fee,
        charge:,
        amount_cents: 5_000,
        taxes_amount_cents: 600,
        precise_coupons_amount_cents: 2000,
        progressive_billing_credit_amount_cents: 1500
      )
    end

    it "serializes the progressive billing credit apart from the coupons amount" do
      expect(result["fee"]).not_to include("wallet_credit_before_tax_amount_cents", "wallet_credit_after_tax_amount_cents", "total_after_credits_amount_cents")
      expect(result["fee"]).to include(
        "total_amount_cents" => 5_000 + 600,
        "precise_coupons_amount_cents" => "2000.0",
        "progressive_billing_credit_amount_cents" => 1500
      )
    end
  end

  context "when the fee predates the progressive billing credit column" do
    let(:fee) { create(:charge_fee, charge:, progressive_billing_credit_amount_cents: nil) }

    it "serializes the progressive billing credit as null" do
      expect(result["fee"]["progressive_billing_credit_amount_cents"]).to be_nil
    end
  end

  context "when fee is not attached to an invoice" do
    let(:fee) { create(:fee, invoice: nil) }

    it "serialize self_billed as false" do
      expect(result["fee"]).to include(
        "lago_invoice_id" => nil,
        "self_billed" => false
      )
    end
  end

  context "when fee is charge" do
    let(:charge) { charge_filter.charge }
    let(:charge_filter) { create(:charge_filter) }

    let(:fee) do
      create(
        :charge_fee,
        charge:,
        charge_filter:,
        properties: {
          charges_from_datetime: Time.current,
          charges_to_datetime: Time.current
        }
      )
    end

    it "serializes the fees with dates boundaries" do
      expect(result["fee"]["from_date"]).not_to be_nil
      expect(result["fee"]["to_date"]).not_to be_nil
      expect(result["fee"]["item"]).to include(
        "type" => fee.fee_type,
        "code" => fee.item_code,
        "name" => fee.item_name,
        "invoice_display_name" => fee.invoice_name,
        "filter_invoice_display_name" => fee.filter_display_name,
        "lago_item_id" => fee.item_id,
        "item_type" => fee.item_type
      )
    end

    context "with pay in advance charge" do
      let(:timestamp) { DateTime.new(2023, 12, 13, 0, 0) }
      let(:fee) do
        create(
          :charge_fee,
          charge:,
          properties: {
            charges_from_datetime: (timestamp - 1.month).beginning_of_day,
            charges_to_datetime: (timestamp - 1.day).end_of_day
          }
        )
      end
      let(:invoice_subscription) do
        create(
          :invoice_subscription,
          invoice: fee.invoice,
          subscription: fee.subscription,
          timestamp:
        )
      end

      before do
        invoice_subscription
        charge.update!(pay_in_advance: true)
        fee.subscription.update!(
          started_at: timestamp - 1.year,
          billing_time: "anniversary",
          subscription_at: timestamp
        )
      end

      it "serializes the fees with dates boundaries" do
        expect(result["fee"]["from_date"]).to eq("2023-12-13T00:00:00+00:00")
        expect(result["fee"]["to_date"]).to eq("2024-01-12T23:59:59+00:00")
        expect(result["fee"]["item"]).to include(
          "type" => fee.fee_type,
          "code" => fee.item_code,
          "name" => fee.item_name,
          "invoice_display_name" => fee.invoice_name,
          "filter_invoice_display_name" => fee.filter_display_name,
          "lago_item_id" => fee.item_id,
          "item_type" => fee.item_type
        )
      end
    end
  end

  context "when fee is add_on" do
    let(:fee) { create(:add_on_fee) }

    it "does not serializes the fees with date boundaries" do
      expect(result["fee"]["from_date"]).to be_nil
      expect(result["fee"]["to_date"]).to be_nil
    end
  end

  context "when fee is fixed_charge" do
    let_it_be(:organization) { create_default(:organization) }
    let_it_be(:customer) { create_default(:customer, organization:) }
    let_it_be(:plan, refind: true) { create_default(:plan, organization:) }
    let(:subscription) { create(:subscription, customer:, plan:) }
    let(:add_on) { create(:add_on, organization:) }
    let(:fixed_charge) { create(:fixed_charge, plan:, add_on:) }
    let(:from_datetime) { "2024-03-30T00:00:00+00:00" }
    let(:to_datetime) { "2024-04-29T23:59:59+00:00" }

    let(:fee) do
      create(
        :fixed_charge_fee,
        subscription:,
        fixed_charge:,
        properties: {
          fixed_charges_from_datetime: Time.zone.parse(from_datetime),
          fixed_charges_to_datetime: Time.zone.parse(to_datetime)
        }
      )
    end

    it "serializes the fee with fixed_charge date boundaries" do
      expect(result["fee"]["lago_fixed_charge_id"]).to eq(fixed_charge.id)
      expect(result["fee"]["from_date"]).not_to be_nil
      expect(result["fee"]["to_date"]).not_to be_nil
      expect(result["fee"]["from_date"]).to eq(from_datetime)
      expect(result["fee"]["to_date"]).to eq(to_datetime)
      expect(result["fee"]["item"]).to include(
        "type" => "fixed_charge",
        "code" => fixed_charge.add_on.code,
        "name" => fixed_charge.add_on.name
      )
      expect(result["fee"]["pay_in_advance"]).to eq(false)
    end

    context "with pay_in_advance fixed charge" do
      let(:fixed_charge) { create(:fixed_charge, plan:, add_on:, pay_in_advance: true) }
      let(:fee) do
        create(
          :fixed_charge_fee,
          subscription:,
          fixed_charge:,
          pay_in_advance: true,
          properties: {
            fixed_charges_from_datetime: Time.zone.parse(from_datetime),
            fixed_charges_to_datetime: Time.zone.parse(to_datetime)
          }
        )
      end

      it "serializes pay_in_advance fixed charge with date boundaries" do
        expect(result["fee"]["lago_fixed_charge_id"]).to eq(fixed_charge.id)
        expect(result["fee"]["from_date"]).not_to be_nil
        expect(result["fee"]["to_date"]).not_to be_nil
        expect(result["fee"]["from_date"]).to eq(from_datetime)
        expect(result["fee"]["to_date"]).to eq(to_datetime)
        expect(result["fee"]["pay_in_advance"]).to eq(true)
        expect(result["fee"]["event_transaction_id"]).to be_nil
      end
    end
  end

  context "when fee is one_off" do
    let(:fee) { create(:one_off_fee) }

    it "does not serializes the fees with date boundaries" do
      expect(result["fee"]["from_date"]).to be_nil
      expect(result["fee"]["to_date"]).to be_nil
    end
  end

  context "when fee is product" do
    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:) }
    let(:invoice) { create(:invoice, organization:, customer:) }
    let(:billable_metric) { create(:billable_metric, organization:) }
    let(:product) do
      create(
        :product,
        organization:,
        billable_metric:,
        code: "compute",
        name: "Compute",
        description: "Compute usage"
      )
    end
    let(:product_filter) do
      create(:product_filter, organization:, product:, invoice_display_name: "Europe")
    end
    let(:billable_metric_filter) do
      create(:billable_metric_filter, organization:, billable_metric:, key: "region", values: ["eu"])
    end
    let(:rate_card) { create(:rate_card, organization:, product:, product_filter:) }
    let(:rate_card_rate) { create(:rate_card_rate, organization:, rate_card:) }
    let(:fee) do
      create(
        :fee,
        fee_type: "product",
        amount_cents: 379,
        precise_amount_cents: 379,
        precise_coupons_amount_cents: 100,
        precise_wallet_coverage_before_tax_amount_cents: 100,
        taxes_amount_cents: 36,
        precise_wallet_coverage_after_tax_amount_cents: 50,
        invoice:,
        invoiceable: product,
        product_filter:,
        rate_card_rate:,
        subscription: nil,
        invoice_display_name: nil
      )
    end

    before do
      create(:product_filter_value, organization:, product_filter:, billable_metric_filter:, value: "eu")
    end

    it "serializes the product and its filter" do
      expect(result["fee"]).to include(
        "wallet_credit_before_tax_amount_cents" => 100,
        "wallet_credit_after_tax_amount_cents" => 50,
        "total_amount_cents" => 379 + 36,
        "total_after_credits_amount_cents" => 379 - 100 - 100 + 36 - 50,
        "sub_total_excluding_taxes_amount_cents" => 379 - 100 - 100,
        "lago_subscription_id" => nil,
        "external_subscription_id" => nil
      )
      expect(result["fee"]["item"]).to include(
        "type" => "product",
        "code" => "compute",
        "name" => "Compute",
        "description" => "Compute usage",
        "invoice_display_name" => "Compute",
        "filters" => {"region" => ["eu"]},
        "filter_invoice_display_name" => "Europe",
        "lago_item_id" => product.id,
        "item_type" => "Product"
      )
    end
  end

  context "when fee is a credit purchase" do
    let(:invoice) { create(:invoice, :credit_purchase) }
    let(:wallet_transaction) { create(:catalog_wallet_transaction, :pending, purchase_amount_cents: 8000, credit_amount_cents: 10_000) }
    let(:fee) do
      create(
        :credit_purchase_fee,
        invoice:,
        wallet_transaction:,
        amount_cents: 8000,
        precise_amount_cents: 8000,
        units: 100,
        unit_amount_cents: 80,
        precise_unit_amount: 0.8,
        invoice_display_name: nil,
        payment_status: :pending
      )
    end

    it "serializes the catalog wallet transaction as the item" do
      expect(result["fee"]).to eq(
        "lago_id" => fee.id,
        "lago_charge_id" => nil,
        "lago_charge_filter_id" => nil,
        "lago_fixed_charge_id" => nil,
        "lago_invoice_id" => invoice.id,
        "lago_true_up_fee_id" => nil,
        "lago_true_up_parent_fee_id" => nil,
        "lago_original_fee_id" => nil,
        "lago_subscription_id" => nil,
        "external_subscription_id" => nil,
        "lago_customer_id" => nil,
        "external_customer_id" => nil,
        "item" => {
          "type" => "credit_purchase",
          "code" => "credit_purchase",
          "name" => "credit_purchase",
          "description" => "credit_purchase",
          "invoice_display_name" => "credit_purchase",
          "filters" => nil,
          "filter_invoice_display_name" => nil,
          "lago_item_id" => wallet_transaction.id,
          "item_type" => "CatalogWalletTransaction",
          "grouped_by" => {}
        },
        "pay_in_advance" => false,
        "invoiceable" => true,
        "amount_cents" => 8000,
        "amount_currency" => "EUR",
        "precise_amount" => "80.0",
        "precise_total_amount" => "80.0",
        "taxes_amount_cents" => 0,
        "taxes_precise_amount" => "0.0",
        "taxes_rate" => 0.0,
        "total_aggregated_units" => nil,
        "total_amount_cents" => 8000,
        "total_amount_currency" => "EUR",
        "units" => "100.0",
        "description" => nil,
        "precise_unit_amount" => "0.8",
        "precise_coupons_amount_cents" => "0.0",
        "progressive_billing_credit_amount_cents" => 0,
        "sub_total_excluding_taxes_amount_cents" => 8000,
        "sub_total_excluding_taxes_precise_amount_cents" => "8000.0",
        "events_count" => nil,
        "payment_status" => "pending",
        "created_at" => fee.created_at.iso8601,
        "succeeded_at" => nil,
        "failed_at" => nil,
        "refunded_at" => nil,
        "amount_details" => {},
        "self_billed" => false,
        "pricing_unit_details" => nil,
        "presentation_breakdowns" => []
      )
    end
  end

  context "when pay_in_advance attributes are included" do
    let(:inclusion) { %i[pay_in_advance] }

    let(:organization) { create(:organization) }
    let(:customer) { create(:customer, organization:) }
    let(:plan) { create(:plan, organization:) }
    let(:subscription) { create(:subscription, customer:, organization:, plan:) }
    let(:charge) { create(:standard_charge, :pay_in_advance, plan:) }

    let(:event) do
      create(
        :event,
        subscription_id: subscription.id,
        organization_id: organization.id,
        customer_id: customer.id
      )
    end

    let(:fee) do
      create(:charge_fee, pay_in_advance: true, subscription:, charge:, pay_in_advance_event_id: event.id, pay_in_advance_event_transaction_id: event.transaction_id)
    end

    it "serializes the pay_in_advance charge attributes" do
      expect(result["fee"]).to include(
        "lago_subscription_id" => subscription.id,
        "external_subscription_id" => subscription.external_id,
        "lago_customer_id" => customer.id,
        "external_customer_id" => customer.external_id,
        "event_transaction_id" => fee.pay_in_advance_event_transaction_id,
        "pay_in_advance" => true,
        "invoiceable" => true
      )
    end
  end

  context "when pricing_unit_usage attributes are included" do
    let!(:pricing_unit_usage) { create(:pricing_unit_usage, fee:) }

    it "serializes the pricing_unit_usage" do
      expect(result["fee"]["pricing_unit_details"]).to be_present
      expect(result["fee"]["pricing_unit_details"]).to include(
        "lago_pricing_unit_id" => pricing_unit_usage.pricing_unit_id,
        "short_name" => pricing_unit_usage.short_name,
        "amount_cents" => pricing_unit_usage.amount_cents
      )
    end
  end
end
