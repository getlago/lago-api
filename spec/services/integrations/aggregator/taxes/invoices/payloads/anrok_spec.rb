# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::Taxes::Invoices::Payloads::Anrok do
  before_all do
    create_default(:organization)
  end

  describe "#body" do
    subject(:payload) { described_class.new(integration:, customer:, invoice:, integration_customer:, fees:).body }

    it_behaves_like "an integration payload", :avalara do
      def build_expected_payload(mapping_codes)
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
              "country" => customer.shipping_country || customer.country,
              "taxable" => customer.tax_identification_number.present?,
              "tax_number" => customer.tax_identification_number
            },
            "fees" => match_array([
              {
                "item_key" => add_on_fee.item_key,
                "item_id" => add_on_fee.id,
                "amount_cents" => 200,
                "item_code" => mapping_codes.dig(:add_on, :external_id)
              },
              {
                "item_key" => fixed_charge_fee.item_key,
                "item_id" => fixed_charge_fee.id,
                "amount_cents" => 150,
                "item_code" => mapping_codes.dig(:fixed_charge, :external_id)
              },
              {
                "item_key" => billable_metric_fee.item_key,
                "item_id" => billable_metric_fee.id,
                "amount_cents" => 300,
                "item_code" => mapping_codes.dig(:billable_metric, :external_id)
              },
              {
                "item_key" => minimum_commitment_fee.item_key,
                "item_id" => minimum_commitment_fee.id,
                "amount_cents" => 400,
                "item_code" => mapping_codes.dig(:minimum_commitment, :external_id)
              },
              {
                "item_key" => subscription_fee.item_key,
                "item_id" => subscription_fee.id,
                "amount_cents" => 500,
                "item_code" => mapping_codes.dig(:subscription, :external_id)
              }
            ]),
            "tax_date" => invoice.issuing_date
          }
        ]
      end

      context "when invoice.issuing_date is too far in the future" do
        it "uses issuing date 30 days in the future at most" do
          invoice.issuing_date = 61.days.from_now.to_date
          expect(payload.sole["issuing_date"]).to eq 30.days.from_now.to_date
        end
      end
    end

    context "with Product fees" do
      subject(:fees_payload) do
        described_class.new(integration:, customer:, invoice:, integration_customer:, fees:).body.sole["fees"]
      end

      let(:organization) { create(:organization) }
      let(:billing_entity) { create(:billing_entity, organization:) }
      let(:integration) { create(:anrok_integration, organization:) }
      let(:customer) { create(:customer, organization:, billing_entity:) }
      let(:integration_customer) { create(:anrok_customer, integration:, customer:) }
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
          :anrok_mapping,
          integration:,
          organization:,
          billing_entity:,
          mappable: fixed_product,
          settings: {external_id: "fixed-product"}
        )
        create(
          :anrok_mapping,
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
              "amount_cents" => 250
            },
            {
              "item_key" => usage_fee.item_key,
              "item_id" => usage_fee.id,
              "item_code" => "usage-product",
              "amount_cents" => 375
            }
          ]
        )
      end
    end

    context "with a charge split in several fees" do
      subject(:fees_payload) do
        described_class.new(integration:, customer:, invoice:, integration_customer:, fees: grouped_fees).body.sole["fees"]
      end

      let(:organization) { create(:organization) }
      let(:billing_entity) { create(:billing_entity, organization:) }
      let(:integration) { create(:anrok_integration, organization:) }
      let(:customer) { create(:customer, organization:, billing_entity:) }
      let(:integration_customer) { create(:anrok_customer, integration:, customer:) }
      let(:invoice) { create(:invoice, organization:, billing_entity:, customer:) }
      let(:charge) { create(:standard_charge, organization:) }
      let(:first_fee) { create(:charge_fee, invoice:, charge:, amount_cents: 300) }
      let(:second_fee) { create(:charge_fee, invoice:, charge:, amount_cents: 200) }
      let(:grouped_fees) { Integrations::Aggregator::Taxes::Invoices::ChargeFeeGroup.build([first_fee, second_fee]) }

      before do
        create(
          :anrok_mapping,
          integration:,
          organization:,
          mappable: charge.billable_metric,
          settings: {external_id: "billable-metric"}
        )
      end

      it "sends one billable metric item for the charge" do
        expect(fees_payload).to eq(
          [
            {
              "item_key" => charge.id,
              "item_id" => charge.id,
              "item_code" => "billable-metric",
              "amount_cents" => 500 # 300 + 200 of the two fees
            }
          ]
        )
      end

      context "when coupons leave fractional cents on the fees" do
        let(:first_fee) { create(:charge_fee, invoice:, charge:, amount_cents: 300, precise_coupons_amount_cents: 100.2) }
        let(:second_fee) { create(:charge_fee, invoice:, charge:, amount_cents: 200, precise_coupons_amount_cents: 0.2) }

        it "rounds the subtotal of the charge" do
          # Fees of 199.8 and 199.8 add up to 399.6, where truncation sent 399.
          expect(fees_payload.sole["amount_cents"]).to eq(400)
        end
      end

      context "when other lines share the leftover cents" do
        let(:third_fee) { create(:charge_fee, invoice:, charge:, amount_cents: 100, precise_coupons_amount_cents: 0.4) }
        let(:add_on_fees) do
          create_list(:add_on_fee, 2, invoice:, amount_cents: 100, precise_coupons_amount_cents: 0.5)
        end
        let(:first_fee) { create(:charge_fee, invoice:, charge:, amount_cents: 100, precise_coupons_amount_cents: 0.4) }
        let(:second_fee) { create(:charge_fee, invoice:, charge:, amount_cents: 100, precise_coupons_amount_cents: 0.4) }
        let(:grouped_fees) do
          Integrations::Aggregator::Taxes::Invoices::ChargeFeeGroup.build([first_fee, second_fee, third_fee, *add_on_fees])
        end

        it "rounds the charge as one line, within one cent of its subtotal" do
          amounts = fees_payload.to_h { |item| [item["item_id"], item["amount_cents"]] }

          # Lines of 298.8, 99.5 and 99.5 add up to 497.8.
          expect(amounts.values_at(charge.id, *add_on_fees.map(&:id))).to eq([299, 100, 99])
        end
      end
    end

    context "with coupons split across fees" do
      subject(:amounts) do
        described_class.new(integration:, customer:, invoice:, integration_customer:, fees:).body.sole["fees"]
          .map { |item| item["amount_cents"] }
      end

      let(:organization) { create(:organization) }
      let(:integration) { create(:anrok_integration, organization:) }
      let(:customer) { create(:customer, organization:) }
      let(:integration_customer) { create(:anrok_customer, integration:, customer:) }
      let(:invoice) { create(:invoice, organization:, customer:, sub_total_excluding_taxes_amount_cents: 600) }
      let(:fees) do
        coupons.map { |coupon| create(:add_on_fee, invoice:, amount_cents: 300, precise_coupons_amount_cents: coupon) }
      end

      context "when the fee subtotals end in .333, .333 and .334" do
        let(:coupons) { [99.667, 99.667, 100.666] }

        it "sends line amounts that add up to the invoice subtotal" do
          expect(amounts).to eq([200, 200, 200])
          expect(amounts.sum).to eq(invoice.sub_total_excluding_taxes_amount_cents)
        end
      end

      context "when the fee subtotals end in .667, .667 and .666" do
        let(:coupons) { [99.333, 99.333, 101.334] }

        it "sends line amounts that add up to the invoice subtotal" do
          expect(amounts).to eq([201, 201, 198])
          expect(amounts.sum).to eq(invoice.sub_total_excluding_taxes_amount_cents)
        end
      end
    end

    context "with a credit purchase fee" do
      subject(:item_code) do
        described_class.new(integration:, customer:, invoice:, integration_customer:, fees: [fee]).body.sole["fees"].sole["item_code"]
      end

      let(:organization) { create(:organization) }
      let(:billing_entity) { create(:billing_entity, organization:) }
      let(:integration) { create(:anrok_integration, organization:) }
      let(:customer) { create(:customer, organization:, billing_entity:) }
      let(:integration_customer) { create(:anrok_customer, integration:, customer:) }
      let(:invoice) { create(:invoice, :credit_purchase, organization:, billing_entity:, customer:) }
      let(:fee) { create(:credit_purchase_fee, invoice:, amount_cents: 8000) }
      let(:billing_entity_mapping_types) { %i[prepaid_credit fallback_item] }
      let(:organization_mapping_types) { %i[prepaid_credit fallback_item] }

      before do
        billing_entity_mapping_types.each do |mapping_type|
          create(
            :anrok_collection_mapping,
            integration:,
            organization:,
            billing_entity:,
            mapping_type:,
            settings: {external_id: "billing-entity-#{mapping_type}"}
          )
        end
        organization_mapping_types.each do |mapping_type|
          create(
            :anrok_collection_mapping,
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
      let(:integration) { create(:anrok_integration) }
      let(:customer) do
        create(
          :customer,
          organization: integration.organization,
          address_line1: "Billing 1",
          city: "Billing City",
          zipcode: "12345",
          country: "FR",
          shipping_address_line1:,
          shipping_city:,
          shipping_zipcode:,
          shipping_country:
        )
      end
      let(:integration_customer) { create(:anrok_customer, customer:, integration:) }
      let(:invoice) { create(:invoice, customer:, organization: integration.organization) }
      let(:contact) do
        described_class.new(integration:, customer:, invoice:, integration_customer:, fees: []).body.sole["contact"]
      end

      context "when shipping fields are empty strings" do
        let(:shipping_address_line1) { "" }
        let(:shipping_city) { "" }
        let(:shipping_zipcode) { "" }
        let(:shipping_country) { "" }

        it "falls back to billing address values" do
          expect(contact).to include(
            "address_line_1" => "Billing 1",
            "city" => "Billing City",
            "zip" => "12345",
            "country" => "FR"
          )
        end
      end

      context "when shipping fields are nil" do
        let(:shipping_address_line1) { nil }
        let(:shipping_city) { nil }
        let(:shipping_zipcode) { nil }
        let(:shipping_country) { nil }

        it "falls back to billing address values" do
          expect(contact).to include(
            "address_line_1" => "Billing 1",
            "city" => "Billing City",
            "zip" => "12345",
            "country" => "FR"
          )
        end
      end

      context "when shipping fields are populated" do
        let(:shipping_address_line1) { "Shipping 1" }
        let(:shipping_city) { "Shipping City" }
        let(:shipping_zipcode) { "67890" }
        let(:shipping_country) { "US" }

        it "uses shipping values over billing" do
          expect(contact).to include(
            "address_line_1" => "Shipping 1",
            "city" => "Shipping City",
            "zip" => "67890",
            "country" => "US"
          )
        end
      end
    end
  end
end
