# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::CreditNotes::Payloads::Xero do
  describe "#body" do
    subject(:payload) { described_class.new(integration_customer:, credit_note:).body }

    it_behaves_like "an integration payload", :xero do
      def build_expected_payload(mapping_codes)
        [
          {
            "currency" => "EUR",
            "external_contact_id" => integration_customer.external_customer_id,
            "fees" =>
           [
             {
               "account_code" => mapping_codes.dig(:add_on, :external_account_code),
               "description" => "Add-on Fee",
               "item_code" => mapping_codes.dig(:add_on, :external_id),
               "precise_unit_amount" => 1.9,
               "taxes_amount_cents" => 0.0,
               "units" => 1
             },
             {
               "account_code" => mapping_codes.dig(:fixed_charge, :external_account_code),
               "description" => "Fixed Charge Fee",
               "item_code" => mapping_codes.dig(:fixed_charge, :external_id),
               "precise_unit_amount" => 1.4,
               "taxes_amount_cents" => 0.0,
               "units" => 1
             },
             {
               "account_code" => mapping_codes.dig(:billable_metric, :external_account_code),
               "description" => "Standard Charge Fee",
               "item_code" => mapping_codes.dig(:billable_metric, :external_id),
               "precise_unit_amount" => 1.8,
               "taxes_amount_cents" => 0.0,
               "units" => 1
             },
             {
               "account_code" => mapping_codes.dig(:minimum_commitment, :external_account_code),
               "description" => "Minimum Commitment Fee",
               "item_code" => mapping_codes.dig(:minimum_commitment, :external_id),
               "precise_unit_amount" => 1.7,
               "taxes_amount_cents" => 0.0,
               "units" => 1
             },
             {
               "account_code" => mapping_codes.dig(:subscription, :external_account_code),
               "description" => "Subscription",
               "item_code" => mapping_codes.dig(:subscription, :external_id),
               "precise_unit_amount" => 1.6,
               "taxes_amount_cents" => 0.0,
               "units" => 1
             }
           ],
            "issuing_date" => "2024-07-08T00:00:00Z",
            "number" => credit_note.number,
            "status" => "AUTHORISED",
            "type" => "ACCRECCREDIT"
          }
        ]
      end

      context "when there are coupons" do
        let(:credit_note) { create(:credit_note, customer:, invoice:, issuing_date: DateTime.new(2024, 7, 8), coupons_adjustment_amount_cents: 50) }

        it "returns coupons with item_code instead of external_id" do
          expect(payload.first["fees"]).to include(
            {
              "account_code" => default_mapping_codes.dig(:coupon, :external_account_code),
              "description" => "Coupons",
              "item_code" => default_mapping_codes.dig(:coupon, :external_id),
              "precise_unit_amount" => -0.5,
              "taxes_amount_cents" => 0,
              "units" => 1
            }
          )
        end

        context "when the tax of the credited fees is mapped" do
          let(:tax) { create(:tax, organization:) }

          before do
            credit_note.items.each { |item| create(:fee_applied_tax, fee: item.fee, tax:) }
            create(:xero_mapping, integration:, mappable: tax, settings: {external_id: "OUTPUT2"})
          end

          it "sends the tax type on the coupon line" do
            expect(payload.first["fees"]).to include(hash_including("description" => "Coupons", "tax_type" => "OUTPUT2"))
          end
        end
      end

      it_behaves_like "a payload with the xero tax type"
    end

    context "with taxes in several currencies" do
      let_it_be(:organization) { create(:organization) }
      let_it_be(:integration) { create(:xero_integration, organization:) }
      let_it_be(:customer) { create(:customer, organization:) }
      let_it_be(:integration_customer) { create(:xero_customer, customer:, integration:) }
      let_it_be(:fallback_mapping) { create(:xero_collection_mapping, integration:, mapping_type: :fallback_item) }

      let(:invoice) { create(:invoice, customer:, organization:, currency:) }
      let(:credit_note) { create(:credit_note, customer:, invoice:, taxes_rate:, taxes_amount_cents:, credit_amount_currency: currency, total_amount_currency: currency) }
      let(:taxes_rate) { 10.0 }
      let(:taxes_amount_cents) { 300 }
      let(:item_amounts) { [1000, 2000] }
      let(:taxes) { payload.first["fees"].map { |line| line["taxes_amount_cents"] } }

      before do
        item_amounts.each do |amount_cents|
          fee = create(:fee, invoice:, amount_cents:, amount_currency: currency)
          create(:credit_note_item, credit_note:, fee:, amount_cents:, amount_currency: currency)
        end
        credit_note.reload
      end

      # Item taxes are 1000 * 10% and 2000 * 10% in the smallest unit, then * 100 / subunit_to_unit.
      {
        "EUR" => [100, 200],
        "JPY" => [100 * 100, 200 * 100],
        "KWD" => [100 * 100 / 1000, 200 * 100 / 1000]
      }.each do |currency, expected|
        context "when the currency is #{currency}" do
          let(:currency) { currency }

          it "sends the tax of each line in hundredths of the currency unit" do
            expect(taxes).to match_array(expected)
          end
        end
      end

      context "when the rounded line taxes do not add up to the credit note tax" do
        let(:taxes_rate) { 10.5 }
        let(:item_amounts) { [1234, 1234, 1234] }
        # 3702 * 10.5% = 388.71
        let(:taxes_amount_cents) { 389 }

        # Each line is 1234 * 10.5% = 129.57, rounded to 130. Their sum is 390, so the first line loses 1.
        {
          "EUR" => [129, 130, 130],
          "JPY" => [129 * 100, 130 * 100, 130 * 100],
          "KWD" => [129 * 100 / 1000.0, 130 * 100 / 1000.0, 130 * 100 / 1000.0]
        }.each do |currency, expected|
          context "when the currency is #{currency}" do
            let(:currency) { currency }

            it "adjusts the first line by a whole smallest unit" do
              expect(taxes).to match_array(expected)
            end
          end
        end
      end
    end
  end
end
