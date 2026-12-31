# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Fonoa::Taxes::Payload do
  subject(:payload) { described_class.new(integration:, integration_customer:, invoice:, fees:, finalized:) }

  let(:organization) { create(:organization) }
  let(:billing_entity) { create(:billing_entity, organization:, code: "entity_fr", country: "FR", state: "IDF", zipcode: "75001") }
  let(:integration) { create(:fonoa_integration, organization:) }
  let(:customer_attributes) { {country: "FR", zipcode: "75002", state: "IDF", timezone: "Europe/Paris"} }
  let(:customer) { create(:customer, organization:, billing_entity:, **customer_attributes) }
  let(:integration_customer) { create(:fonoa_customer, integration:, customer:) }
  let(:issuing_date) { Date.new(2026, 12, 15) }
  let(:invoice) do
    create(:invoice, organization:, billing_entity:, customer:, issuing_date:, number: "LAGO-001", currency: "EUR")
  end
  let(:finalized) { false }
  let(:fee_amounts) { [10_000, 5_000, 3_000] }
  let(:fees) do
    fee_amounts.each_with_index.map do |cents, index|
      build(:fee, invoice:, organization:, billing_entity:, invoice_display_name: "Fee #{index + 1}", amount_cents: cents)
    end
  end
  let(:tax_code) { "fs_0504020000" }

  before do
    create(:fonoa_collection_mapping, integration:, mapping_type: :fallback_item, settings: {external_id: tax_code, external_name: "SaaS"})
  end

  describe "#body" do
    subject(:body) { payload.body }

    let(:expected_body) do
      {
        supplier: {id: "entity_fr", taxable: true, country: "fr"},
        customer: {taxable: false, country: "fr"},
        transaction: {
          currency: "EUR",
          price_includes_tax: false,
          date: "2026-12-15T00:00:00+01:00",
          description: "lago_invoice:#{invoice.id}",
          items: [
            {id: "1", unit_price: JSON::Fragment.new("100.0"), quantity: 1, tax_category_code: tax_code, description: "Fee 1"},
            {id: "2", unit_price: JSON::Fragment.new("50.0"), quantity: 1, tax_category_code: tax_code, description: "Fee 2"},
            {id: "3", unit_price: JSON::Fragment.new("30.0"), quantity: 1, tax_category_code: tax_code, description: "Fee 3"}
          ]
        }
      }
    end

    it "builds the draft body without transaction id" do
      expect(body).to eq(expected_body)
    end

    it "is memoized" do
      expect(payload.body).to equal(payload.body)
    end

    context "when finalized" do
      let(:finalized) { true }

      it "adds the invoice id and number" do
        expected_body[:transaction] = expected_body[:transaction].merge(
          id: invoice.id,
          description: "lago_invoice:#{invoice.id} LAGO-001"
        )
        expect(body).to eq(expected_body)
      end
    end

    context "when the invoice is not stored" do
      let(:invoice) { build(:invoice, organization:, billing_entity:, customer:, issuing_date:, currency: "EUR") }

      it "sends lago_draft as description" do
        expect(body[:transaction][:description]).to eq("lago_draft")
      end
    end

    context "when the customer has a tax identification number" do
      let(:customer_attributes) { super().merge(tax_identification_number: "FR123") }

      it "marks the customer as taxable" do
        expect(body[:customer]).to eq({taxable: true, country: "fr"})
      end
    end

    context "with persisted fees" do
      let(:fees) do
        fee_amounts.map do |cents|
          create(:fee, invoice:, organization:, billing_entity:, amount_cents: cents, invoice_display_name: "Persisted")
        end
      end

      it "uses the fee id, in the given order" do
        expect(body[:transaction][:items].pluck(:id)).to eq(fees.map(&:id))
        expect(body[:transaction][:items].pluck(:unit_price).map(&:json)).to eq(%w[100.0 50.0 30.0])
      end
    end

    context "with a long fee name" do
      let(:fee_amounts) { [100] }
      let(:fees) do
        [build(:fee, invoice:, organization:, billing_entity:, invoice_display_name: "a" * 200, amount_cents: 100)]
      end

      it "cuts the description to 128 characters" do
        expect(body[:transaction][:items].first[:description]).to eq("a" * 128)
      end
    end

    context "with two billing entities" do
      let(:other_entity) { create(:billing_entity, organization:, code: "entity_us", country: "FR") }
      let(:other_invoice) do
        create(:invoice, organization:, billing_entity: other_entity, customer: create(:customer, organization:, billing_entity: other_entity, country: "FR"))
      end

      it "sends the supplier id of each issuing entity" do
        other = described_class.new(integration:, integration_customer:, invoice: other_invoice, fees: [])

        expect([body.dig(:supplier, :id), other.body.dig(:supplier, :id)]).to eq(%w[entity_fr entity_us])
      end
    end

    context "with the shipping address" do
      let(:customer_attributes) do
        {country: "FR", timezone: "Europe/Paris", shipping_country: "DE", shipping_zipcode: "10115"}
      end

      it "uses its country" do
        expect(body[:customer]).to eq({taxable: false, country: "de"})
      end
    end

    context "with a us customer" do
      let(:customer_attributes) { {country: "US", state: "CA", zipcode: "94105", timezone: "UTC"} }

      it "sends tax region and zip code" do
        expect(body[:customer]).to eq({taxable: false, country: "us", tax_region: "CA", zip_code: "94105"})
      end
    end

    context "with a ca customer" do
      let(:customer_attributes) { {country: "CA", state: "QC", zipcode: "H2Y", timezone: "UTC"} }

      it "sends the tax region and no zip code" do
        expect(body[:customer]).to eq({taxable: false, country: "ca", tax_region: "QC"})
      end
    end

    context "with us and ca supplier" do
      let(:billing_entity) { create(:billing_entity, organization:, code: "us_entity", country: "US", state: "NY", zipcode: "10001") }

      it "sends the supplier tax region and zip code" do
        expect(body[:supplier]).to eq({id: "us_entity", taxable: true, country: "us", tax_region: "NY", zip_code: "10001"})
      end
    end

    context "with a charge fee whose billable metric has its own mapping" do
      let(:charge) { create(:standard_charge, billable_metric: create(:billable_metric, organization:)) }
      let(:charge_fee) do
        build(:charge_fee, invoice:, organization:, billing_entity:, charge:, invoice_display_name: "Charge", amount_cents: 2_000)
      end
      let(:fees) { [build(:fee, invoice:, organization:, billing_entity:, invoice_display_name: "Fee", amount_cents: 1_000), charge_fee] }

      before do
        create(:fonoa_mapping, integration:, mappable: charge_fee.billable_metric, settings: {external_id: "fs_0101000000", external_name: "Metric"})
      end

      it "sends the tax category code of each fee" do
        expect(body[:transaction][:items].pluck(:tax_category_code)).to eq([tax_code, "fs_0101000000"])
      end
    end

    describe "date in the customer timezone" do
      let(:issuing_date) { Date.new(2026, 3, 29) }

      {
        "Europe/Paris" => "2026-03-29T00:00:00+01:00",
        "Pacific/Kiritimati" => "2026-03-29T00:00:00+14:00",
        "Pacific/Pago_Pago" => "2026-03-29T00:00:00-11:00"
      }.each do |timezone, expected_date|
        context "with #{timezone}" do
          # Not every zone is accepted by the customer validation, but the column can hold any tz name.
          before { customer.update_column(:timezone, timezone) } # rubocop:disable Rails/SkipsModelValidations

          it "sends midnight of the issuing date" do
            expect(body.dig(:transaction, :date)).to eq(expected_date)
          end
        end
      end
    end

    describe "refusals" do
      let(:calculations_url) { "https://api-demo.fonoa.com/tax/v2/calculations" }

      def calculate_with_client
        Integrations::Fonoa::Client.new(integration:).calculate(payload.body)
      end

      context "when a fee has no mapping" do
        before { IntegrationCollectionMappings::BaseCollectionMapping.delete_all }

        it "raises tax_category_code_missing and sends nothing" do
          expect { calculate_with_client }
            .to raise_error(Integrations::Fonoa::Taxes::Error) { |error| expect(error.code).to eq("tax_category_code_missing") }
          expect(WebMock).not_to have_requested(:post, calculations_url)
        end
      end

      context "when only one fee has no mapping" do
        let(:charge) { create(:standard_charge, billable_metric: create(:billable_metric, organization:)) }
        let(:charge_fee) { build(:charge_fee, invoice:, organization:, billing_entity:, charge:, amount_cents: 2_000) }
        let(:fees) { [charge_fee, build(:fee, invoice:, organization:, billing_entity:, amount_cents: 1_000)] }

        before do
          IntegrationCollectionMappings::BaseCollectionMapping.delete_all
          create(:fonoa_mapping, integration:, mappable: charge_fee.billable_metric)
        end

        it "raises tax_category_code_missing" do
          expect { payload.body }
            .to raise_error(Integrations::Fonoa::Taxes::Error) { |error| expect(error.code).to eq("tax_category_code_missing") }
        end
      end

      context "when there are more than 100 lines" do
        let(:fee_amounts) { Array.new(101, 100) }

        it "raises too_many_lines and sends nothing" do
          expect { calculate_with_client }.to raise_error(Integrations::Fonoa::Taxes::Error) { |error|
            expect(error.code).to eq("too_many_lines")
            expect(error.message).to eq("Fonoa accepts at most 100 lines per calculation")
          }
          expect(WebMock).not_to have_requested(:post, calculations_url)
        end
      end

      context "when the currency has 3 decimals" do
        let(:invoice) do
          create(:invoice, organization:, billing_entity:, customer:, issuing_date:, number: "LAGO-001", currency: "KWD")
        end

        it "raises currency_not_supported and sends nothing" do
          expect { calculate_with_client }.to raise_error(Integrations::Fonoa::Taxes::Error) { |error|
            expect(error.code).to eq("currency_not_supported")
            expect(error.message).to eq("Fonoa supports currencies with at most 2 decimals")
          }
          expect(WebMock).not_to have_requested(:post, calculations_url)
        end
      end

      context "when the currency has no decimals" do
        let(:invoice) do
          create(:invoice, organization:, billing_entity:, customer:, issuing_date:, number: "LAGO-001", currency: "JPY")
        end

        it "builds the body with the currency" do
          expect(payload.body[:transaction][:items].size).to eq(3)
          expect(payload.body[:transaction][:currency]).to eq("JPY")
        end
      end

      context "with exactly 100 lines" do
        let(:fee_amounts) { Array.new(100, 100) }

        it "builds the body" do
          expect(payload.body[:transaction][:items].size).to eq(100)
        end
      end

      context "when a us customer has no zip code" do
        let(:customer_attributes) { {country: "US", state: "CA", zipcode: nil, timezone: "UTC"} }

        it "raises validation and sends nothing" do
          expect { calculate_with_client }.to raise_error(Integrations::Fonoa::Taxes::Error) { |error|
            expect(error.code).to eq("validation")
            expect(error.message).to eq("customer.zip_code: Missing parameter")
          }
          expect(WebMock).not_to have_requested(:post, calculations_url)
        end
      end

      ["ABC", "9410", "94105-12"].each do |zipcode|
        context "when a us customer has the zip code #{zipcode.inspect}" do
          let(:customer_attributes) { {country: "US", state: "CA", zipcode:, timezone: "UTC"} }

          it "raises validation and sends nothing" do
            expect { calculate_with_client }.to raise_error(Integrations::Fonoa::Taxes::Error) { |error|
              expect(error.code).to eq("validation")
              expect(error.message).to eq("customer.zip_code: Must have 5 or 9 digits")
            }
            expect(WebMock).not_to have_requested(:post, calculations_url)
          end
        end
      end

      ["94105-1234", "941051234", "94105 1234", " 94105", "94105-", "A94105"].each do |zipcode|
        context "when a us customer has the zip code #{zipcode.inspect}" do
          let(:customer_attributes) { {country: "US", state: "CA", zipcode:, timezone: "UTC"} }

          it "sends the zip code as it is" do
            expect(payload.body[:customer][:zip_code]).to eq(zipcode)
          end
        end
      end

      context "when the customer has no country" do
        let(:customer_attributes) { {country: nil, zipcode: "75002", timezone: "UTC"} }

        it "raises validation and sends nothing" do
          expect { calculate_with_client }.to raise_error(Integrations::Fonoa::Taxes::Error) { |error|
            expect(error.code).to eq("validation")
            expect(error.message).to eq("customer.country: Missing parameter")
          }
          expect(WebMock).not_to have_requested(:post, calculations_url)
        end
      end
    end
  end

  describe "#lines" do
    it "returns frozen lines in the given order" do
      expect(payload.lines).to be_frozen
      expect(payload.lines.map(&:fee)).to eq(fees)
      expect(payload.lines.map(&:amount_cents)).to eq([10_000, 5_000, 3_000])
      expect(payload.lines.map(&:line_id)).to eq(%w[1 2 3])
      expect(payload.lines.map(&:tax_category_code)).to all(eq(tax_code))
      expect(payload.lines).to all(be_frozen)
    end

    context "with a fractional coupon amount" do
      let(:fee_amounts) { [1_000] }
      let(:fees) do
        [build(:fee, invoice:, organization:, billing_entity:, amount_cents: 1_000, precise_coupons_amount_cents: BigDecimal("333.333"))]
      end

      it "rounds the amount once" do
        # 1000 - 333.333 = 666.667 cents, rounded to 667, sent as 6.67
        expect(payload.lines.map(&:amount_cents)).to eq([667])
        expect(payload.body[:transaction][:items].first[:unit_price].json).to eq("6.67")
      end
    end

    context "with a coupon split over several fees" do
      let(:fee_amounts) { [1_000, 1_000, 1_000] }
      let(:fees) do
        fee_amounts.map do |amount_cents|
          build(:fee, invoice:, organization:, billing_entity:, amount_cents:, precise_coupons_amount_cents: BigDecimal("333.3333"))
        end
      end

      it "gives the cents lost by flooring to the largest remainders, in line order on ties" do
        # Each line is 1000 - 333.3333 = 666.6667 cents. Floored: 3 * 666 = 1998.
        # Subtotal: (3 * 666.6667).round = 2000, so the first 2 lines get 1 more cent.
        expect(payload.lines.map(&:amount_cents)).to eq([667, 667, 666])
        expect(payload.lines.sum(&:amount_cents)).to eq(2_000)
      end
    end
  end

  describe "#currency" do
    it "returns the invoice currency" do
      expect(payload.currency).to eq("EUR")
    end
  end
end
