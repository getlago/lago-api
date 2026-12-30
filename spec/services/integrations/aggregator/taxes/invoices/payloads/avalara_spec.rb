# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::Taxes::Invoices::Payloads::Avalara do
  before_all do
    create_default(:organization)
  end

  describe "#body" do
    subject(:payload) { described_class.new(integration:, customer:, invoice:, integration_customer:, fees:).body }

    it_behaves_like "an integration payload", :avalara do
      def build_expected_payload(mapping_codes, negative_amount: false)
        [
          {
            "issuing_date" => invoice.issuing_date,
            "currency" => invoice.currency,
            "contact" => {
              "external_id" => integration_customer&.external_customer_id || customer.external_id,
              "name" => customer.name,
              "address_line_1" => customer.shipping_address_line1 || customer.address_line1,
              "city" => customer.shipping_city || customer.city,
              "zip" => customer.shipping_zipcode || customer.zipcode,
              "region" => customer.shipping_state || customer.state,
              "country" => customer.shipping_country || customer.country,
              "taxable" => customer.tax_identification_number.present?,
              "tax_number" => customer.tax_identification_number
            },
            "billing_entity" => {
              "address_line_1" => customer.billing_entity.address_line1,
              "city" => customer.billing_entity.city,
              "zip" => customer.billing_entity.zipcode,
              "region" => customer.billing_entity.state,
              "country" => customer.billing_entity.country
            },
            "fees" => match_array([
              {
                "item_key" => add_on_fee.item_key,
                "item_id" => add_on_fee.id,
                "amount" => negative_amount ? "-2.0" : "2.0",
                "unit" => 2.0,
                "item_code" => mapping_codes.dig(:add_on, :external_id)
              },
              {
                "item_key" => fixed_charge_fee.item_key,
                "item_id" => fixed_charge_fee.id,
                "amount" => negative_amount ? "-1.5" : "1.5",
                "unit" => 6.0,
                "item_code" => mapping_codes.dig(:fixed_charge, :external_id)
              },
              {
                "item_key" => billable_metric_fee.item_key,
                "item_id" => billable_metric_fee.id,
                "amount" => negative_amount ? "-3.0" : "3.0",
                "unit" => 3.0,
                "item_code" => mapping_codes.dig(:billable_metric, :external_id)
              },
              {
                "item_key" => minimum_commitment_fee.item_key,
                "item_id" => minimum_commitment_fee.id,
                "amount" => negative_amount ? "-4.0" : "4.0",
                "unit" => 4.0,
                "item_code" => mapping_codes.dig(:minimum_commitment, :external_id)
              },
              {
                "item_key" => subscription_fee.item_key,
                "item_id" => subscription_fee.id,
                "amount" => negative_amount ? "-5.0" : "5.0",
                "unit" => 5.0,
                "item_code" => mapping_codes.dig(:subscription, :external_id)
              }
            ])
          }
        ]
      end

      context "when invoice is voided" do
        before { invoice.voided! }

        it "returns the payload body" do
          expect(payload).to match_array build_expected_payload(default_mapping_codes, negative_amount: true)
        end
      end
    end

    context "with Product fees" do
      subject(:fees_payload) do
        described_class.new(integration:, customer:, invoice:, integration_customer:, fees:).body.sole["fees"]
      end

      let(:organization) { create(:organization) }
      let(:billing_entity) { create(:billing_entity, organization:) }
      let(:integration) { create(:avalara_integration, organization:) }
      let(:customer) { create(:customer, organization:, billing_entity:) }
      let(:integration_customer) { create(:avalara_customer, integration:, customer:) }
      let(:invoice) { create(:invoice, organization:, billing_entity:, customer:) }
      let(:subscription) { create(:subscription, organization:, customer:) }
      let(:fixed_product) { create(:product, :fixed, organization:) }
      let(:usage_product) { create(:product, organization:) }
      let(:fixed_rate_card) { create(:rate_card, organization:, product: fixed_product) }
      let(:usage_rate_card) { create(:rate_card, organization:, product: usage_product) }
      let(:fixed_rate) { create(:rate_card_rate, organization:, rate_card: fixed_rate_card) }
      let(:usage_rate) { create(:rate_card_rate, organization:, rate_card: usage_rate_card) }
      let(:fixed_fee) do
        create(:product_fee, invoice:, subscription:, rate_card_rate: fixed_rate, units: 2, amount_cents: 250)
      end
      let(:usage_fee) do
        create(:product_fee, invoice:, subscription:, rate_card_rate: usage_rate, units: 3, amount_cents: 375)
      end
      let(:fees) { [fixed_fee, usage_fee] }

      before do
        create(
          :avalara_mapping,
          integration:,
          organization:,
          billing_entity:,
          mappable: fixed_product,
          settings: {external_id: "fixed-product"}
        )
        create(
          :avalara_mapping,
          integration:,
          organization:,
          mappable: usage_product,
          settings: {external_id: "usage-product"}
        )
      end

      it "uses Product mappings for fixed and usage fees" do
        expect(fees_payload).to match_array(
          [
            {
              "item_key" => fixed_fee.item_key,
              "item_id" => fixed_fee.id,
              "item_code" => "fixed-product",
              "unit" => 2.0,
              "amount" => "2.5"
            },
            {
              "item_key" => usage_fee.item_key,
              "item_id" => usage_fee.id,
              "item_code" => "usage-product",
              "unit" => 3.0,
              "amount" => "3.75"
            }
          ]
        )
      end

      context "with deferred cycle-scoped Max Percentage pricing" do
        let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }
        let(:metric) { create(:max_billable_metric, organization:, field_name: "value") }
        let(:usage_product) { create(:product, organization:, billable_metric: metric) }
        let(:started_at) { Time.utc(2027, 1, 1) }
        let(:switch_at) { Time.utc(2027, 1, 16) }
        let(:timestamp) { Time.utc(2027, 1, 20) }
        let(:contract) { create(:contract, organization:, customer:, started_at:) }
        let(:usage) { Contracts::CurrentUsageService.call!(contract:, timestamp:, apply_taxes: false).rate_card_usages.sole }
        let(:fees) { usage.fees }

        before do
          create(:rate_card_rate, organization:, rate_card: usage_rate_card, effective_from: started_at,
            rate_properties: {amount: "1"})
          create(:rate_card_rate, organization:, rate_card: usage_rate_card, effective_from: switch_at,
            rate_model: :percentage, rate_properties: {rate: "10", fixed_amount: "2"})
          create(:contract_rate_card, organization:, contract:, rate_card: usage_rate_card, billing_scope: :cycle,
            effective_date: started_at.to_date, billing_anchor_date: started_at.to_date)
          [[started_at + 1.day, 10], [switch_at + 1.day, 6]].each do |at, value|
            create(:event, organization:, customer:, external_subscription_id: contract.external_id,
              code: metric.code, timestamp: at, properties: {value:})
          end
        end

        it "reports the closing quantity without changing either tax line's priced units" do
          # Deferred pricing remains €10 at the old rate plus 10 × 10% + €2 at the new rate.
          expect(usage).to have_attributes(units: 10, events_count: 2, amount_cents: 1000 + 300)
          expect(fees.map { |fee| [fee.units, fee.events_count, fee.amount_cents] }).to eq([[10, 1, 1000], [10, 1, 300]])
          expect(fees_payload).to eq([
            {
              "item_key" => fees.first.item_key, "item_id" => fees.first.item_id, "item_code" => "usage-product",
              "unit" => 10, "amount" => "10.0"
            },
            {
              "item_key" => fees.last.item_key, "item_id" => fees.last.item_id, "item_code" => "usage-product",
              "unit" => 10, "amount" => "3.0"
            }
          ])
        end
      end
    end

    context "with coupons split across fees" do
      subject(:amounts) do
        described_class.new(integration:, customer:, invoice:, integration_customer:, fees:).body.sole["fees"]
          .map { |item| item["amount"] }
      end

      let(:organization) { create(:organization) }
      let(:integration) { create(:avalara_integration, organization:) }
      let(:customer) { create(:customer, organization:) }
      let(:integration_customer) { create(:avalara_customer, integration:, customer:) }
      let(:invoice) { create(:invoice, organization:, customer:, sub_total_excluding_taxes_amount_cents: 600) }
      let(:fees) do
        coupons.map { |coupon| create(:add_on_fee, invoice:, amount_cents: 300, precise_coupons_amount_cents: coupon) }
      end

      context "when the fee subtotals end in .333, .333 and .334" do
        let(:coupons) { [99.667, 99.667, 100.666] }

        it "sends line amounts that add up to the invoice subtotal" do
          expect(amounts).to eq(%w[2.0 2.0 2.0])
          expect(amounts.sum { |amount| BigDecimal(amount) * 100 }).to eq(invoice.sub_total_excluding_taxes_amount_cents)
        end
      end

      context "when the fee subtotals end in .667, .667 and .666" do
        let(:coupons) { [99.333, 99.333, 101.334] }

        it "sends line amounts that add up to the invoice subtotal" do
          expect(amounts).to eq(%w[2.01 2.01 1.98])
          expect(amounts.sum { |amount| BigDecimal(amount) * 100 }).to eq(invoice.sub_total_excluding_taxes_amount_cents)
        end

        context "when the invoice is voided" do
          before { invoice.voided! }

          it "sends the negated allocated amounts" do
            expect(amounts).to eq(%w[-2.01 -2.01 -1.98])
          end
        end
      end
    end

    context "with a credit purchase fee" do
      subject(:item_code) do
        described_class.new(integration:, customer:, invoice:, integration_customer:, fees: [fee]).body.sole["fees"].sole["item_code"]
      end

      let(:organization) { create(:organization) }
      let(:billing_entity) { create(:billing_entity, organization:) }
      let(:integration) { create(:avalara_integration, organization:) }
      let(:customer) { create(:customer, organization:, billing_entity:) }
      let(:integration_customer) { create(:avalara_customer, integration:, customer:) }
      let(:invoice) { create(:invoice, :credit_purchase, organization:, billing_entity:, customer:) }
      let(:fee) { create(:credit_purchase_fee, invoice:, amount_cents: 8000) }
      let(:billing_entity_mapping_types) { %i[prepaid_credit fallback_item] }
      let(:organization_mapping_types) { %i[prepaid_credit fallback_item] }

      before do
        billing_entity_mapping_types.each do |mapping_type|
          create(
            :avalara_collection_mapping,
            integration:,
            organization:,
            billing_entity:,
            mapping_type:,
            settings: {external_id: "billing-entity-#{mapping_type}"}
          )
        end
        organization_mapping_types.each do |mapping_type|
          create(
            :avalara_collection_mapping,
            integration:,
            organization:,
            mapping_type:,
            settings: {external_id: "organization-#{mapping_type}"}
          )
        end
      end

      it "uses the billing entity prepaid credit mapping" do
        expect(item_code).to eq("billing-entity-prepaid_credit")
      end

      context "without a billing entity prepaid credit mapping" do
        let(:billing_entity_mapping_types) { %i[fallback_item] }

        it "uses the billing entity fallback item" do
          expect(item_code).to eq("billing-entity-fallback_item")
        end
      end

      context "without billing entity mappings" do
        let(:billing_entity_mapping_types) { [] }

        it "uses the organization prepaid credit mapping" do
          expect(item_code).to eq("organization-prepaid_credit")
        end

        context "without an organization prepaid credit mapping" do
          let(:organization_mapping_types) { %i[fallback_item] }

          it "uses the organization fallback item" do
            expect(item_code).to eq("organization-fallback_item")
          end
        end
      end
    end

    describe "shipping address fallback" do
      let(:integration) { create(:avalara_integration) }
      let(:customer) do
        create(
          :customer,
          organization: integration.organization,
          address_line1: "Billing 1",
          city: "Billing City",
          zipcode: "12345",
          state: "Billing State",
          country: "FR",
          shipping_address_line1:,
          shipping_city:,
          shipping_zipcode:,
          shipping_state:,
          shipping_country:
        )
      end
      let(:integration_customer) { create(:avalara_customer, customer:, integration:) }
      let(:invoice) { create(:invoice, customer:, organization: integration.organization) }
      let(:contact) do
        described_class.new(integration:, customer:, invoice:, integration_customer:, fees: []).body.sole["contact"]
      end

      context "when shipping fields are empty strings" do
        let(:shipping_address_line1) { "" }
        let(:shipping_city) { "" }
        let(:shipping_zipcode) { "" }
        let(:shipping_state) { "" }
        let(:shipping_country) { "" }

        it "falls back to billing address values" do
          expect(contact).to include(
            "address_line_1" => "Billing 1",
            "city" => "Billing City",
            "zip" => "12345",
            "region" => "Billing State",
            "country" => "FR"
          )
        end
      end

      context "when shipping fields are nil" do
        let(:shipping_address_line1) { nil }
        let(:shipping_city) { nil }
        let(:shipping_zipcode) { nil }
        let(:shipping_state) { nil }
        let(:shipping_country) { nil }

        it "falls back to billing address values" do
          expect(contact).to include(
            "address_line_1" => "Billing 1",
            "city" => "Billing City",
            "zip" => "12345",
            "region" => "Billing State",
            "country" => "FR"
          )
        end
      end

      context "when shipping fields are populated" do
        let(:shipping_address_line1) { "Shipping 1" }
        let(:shipping_city) { "Shipping City" }
        let(:shipping_zipcode) { "67890" }
        let(:shipping_state) { "Shipping State" }
        let(:shipping_country) { "US" }

        it "uses shipping values over billing" do
          expect(contact).to include(
            "address_line_1" => "Shipping 1",
            "city" => "Shipping City",
            "zip" => "67890",
            "region" => "Shipping State",
            "country" => "US"
          )
        end
      end
    end
  end
end
