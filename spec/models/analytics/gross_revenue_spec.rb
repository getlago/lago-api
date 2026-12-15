# frozen_string_literal: true

require "rails_helper"

RSpec.describe Analytics::GrossRevenue do
  describe ".cache_key" do
    subject(:gross_revenue_cache_key) { described_class.cache_key(organization_id, **args) }

    let(:organization_id) { SecureRandom.uuid }
    let(:billing_entity_id) { SecureRandom.uuid }
    let(:external_customer_id) { "customer_01" }
    let(:currency) { "EUR" }
    let(:months) { 12 }
    let(:date) { Date.current.strftime("%Y-%m-%d") }

    context "with no arguments" do
      let(:args) { {} }
      let(:cache_key) { "gross-revenue/#{date}/#{organization_id}////" }

      it "returns the cache key" do
        expect(gross_revenue_cache_key).to eq(cache_key)
      end
    end

    context "with customer external id, currency and months" do
      let(:args) { {external_customer_id:, currency:, months:} }

      let(:cache_key) do
        "gross-revenue/#{date}/#{organization_id}//#{external_customer_id}/#{currency}/#{months}"
      end

      it "returns the cache key" do
        expect(gross_revenue_cache_key).to eq(cache_key)
      end

      context "with billing entity id" do
        let(:args) { {external_customer_id:, currency:, months:, billing_entity_id:} }
        let(:cache_key) do
          "gross-revenue/#{date}/#{organization_id}/#{billing_entity_id}/#{external_customer_id}/#{currency}/#{months}"
        end

        it "returns the cache key" do
          expect(gross_revenue_cache_key).to eq(cache_key)
        end
      end
    end

    context "with customer external id" do
      let(:args) { {external_customer_id:} }

      let(:cache_key) do
        "gross-revenue/#{date}/#{organization_id}//#{external_customer_id}//"
      end

      it "returns the cache key" do
        expect(gross_revenue_cache_key).to eq(cache_key)
      end
    end

    context "with currency" do
      let(:args) { {currency:} }
      let(:cache_key) { "gross-revenue/#{date}/#{organization_id}///#{currency}/" }

      it "returns the cache key" do
        expect(gross_revenue_cache_key).to eq(cache_key)
      end
    end

    context "with billing entity id" do
      let(:args) { {billing_entity_id:} }
      let(:cache_key) { "gross-revenue/#{date}/#{organization_id}/#{billing_entity_id}///" }

      it "returns the cache key" do
        expect(gross_revenue_cache_key).to eq(cache_key)
      end
    end
  end

  describe ".find_all_by" do
    subject(:gross_revenues) { described_class.find_all_by(organization.id, **args) }

    let_it_be(:customer) { create_default(:customer) }
    let_it_be(:organization) { create_default(:organization, created_at: 3.months.ago) }
    let(:billing_entity1) { organization.default_billing_entity }
    let(:invoices) {
      [
        create(:invoice, organization:, total_amount_cents: 1000, issuing_date: 1.month.ago, billing_entity: billing_entity1),
        create(:invoice, organization:, total_amount_cents: 2000, issuing_date: 1.month.ago, billing_entity: billing_entity2),
        create(:invoice, organization:, total_amount_cents: 3000, issuing_date: 2.months.ago, billing_entity: billing_entity1),
        create(:invoice, organization:, total_amount_cents: 4000, issuing_date: 2.months.ago, billing_entity: billing_entity2)
      ]
    }

    let_it_be(:billing_entity2) { create(:billing_entity, organization: organization) }

    before { invoices }

    context "when no filters passed" do
      let(:args) { {} }

      it "returns gross revenues split per (month, currency, billing_entity_id)" do
        expect(gross_revenues).to match_array([hash_including({
          "month" => Time.current.beginning_of_month - 2.months,
          "currency" => "EUR",
          "billing_entity_id" => billing_entity1.id,
          "invoices_count" => 1,
          "amount_cents" => 3000.0
        }), hash_including({
          "month" => Time.current.beginning_of_month - 2.months,
          "currency" => "EUR",
          "billing_entity_id" => billing_entity2.id,
          "invoices_count" => 1,
          "amount_cents" => 4000.0
        }), hash_including({
          "month" => Time.current.beginning_of_month - 1.month,
          "currency" => "EUR",
          "billing_entity_id" => billing_entity1.id,
          "invoices_count" => 1,
          "amount_cents" => 1000.0
        }), hash_including({
          "month" => Time.current.beginning_of_month - 1.month,
          "currency" => "EUR",
          "billing_entity_id" => billing_entity2.id,
          "invoices_count" => 1,
          "amount_cents" => 2000.0
        })])
      end

      context "when an organization has multiple billing entities with different currencies" do
        let(:invoices) {
          [
            create(:invoice, organization:, total_amount_cents: 1000, issuing_date: 1.month.ago, billing_entity: billing_entity1, currency: "USD"),
            create(:invoice, organization:, total_amount_cents: 2000, issuing_date: 1.month.ago, billing_entity: billing_entity2, currency: "EUR"),
            create(:invoice, organization:, total_amount_cents: 3000, issuing_date: 2.months.ago, billing_entity: billing_entity1, currency: "USD"),
            create(:invoice, organization:, total_amount_cents: 4000, issuing_date: 2.months.ago, billing_entity: billing_entity2, currency: "EUR")
          ]
        }

        it "returns gross revenues grouped by currencies and billing entities" do
          expect(gross_revenues).to match_array([hash_including({
            "month" => Time.current.beginning_of_month - 1.month,
            "currency" => "USD",
            "billing_entity_id" => billing_entity1.id,
            "invoices_count" => 1,
            "amount_cents" => 1000.0
          }), hash_including({
            "month" => Time.current.beginning_of_month - 1.month,
            "currency" => "EUR",
            "billing_entity_id" => billing_entity2.id,
            "invoices_count" => 1,
            "amount_cents" => 2000.0
          }), hash_including({
            "month" => Time.current.beginning_of_month - 2.months,
            "currency" => "USD",
            "billing_entity_id" => billing_entity1.id,
            "invoices_count" => 1,
            "amount_cents" => 3000.0
          }), hash_including({
            "month" => Time.current.beginning_of_month - 2.months,
            "currency" => "EUR",
            "billing_entity_id" => billing_entity2.id,
            "invoices_count" => 1,
            "amount_cents" => 4000.0
          })])
        end
      end

      context "when a customer has invoices across multiple billing entities in the same month and currency" do
        let(:customer) { create(:customer, organization:) }
        let(:invoices) {
          [
            create(:invoice, organization:, customer:, total_amount_cents: 1000, issuing_date: 1.month.ago, billing_entity: billing_entity1),
            create(:invoice, organization:, customer:, total_amount_cents: 2000, issuing_date: 1.month.ago, billing_entity: billing_entity2)
          ]
        }

        it "emits one row per billing entity for the same (month, currency) bucket" do
          expect(gross_revenues).to match_array([hash_including({
            "month" => Time.current.beginning_of_month - 1.month,
            "currency" => "EUR",
            "billing_entity_id" => billing_entity1.id,
            "invoices_count" => 1,
            "amount_cents" => 1000.0
          }), hash_including({
            "month" => Time.current.beginning_of_month - 1.month,
            "currency" => "EUR",
            "billing_entity_id" => billing_entity2.id,
            "invoices_count" => 1,
            "amount_cents" => 2000.0
          })])
        end
      end
    end

    context "when filtering by billing_entity_id" do
      let(:args) { {billing_entity_id: billing_entity1.id} }

      it "returns all gross revenues for the billing entity" do
        expect(gross_revenues).to match_array([hash_including({
          "month" => Time.current.beginning_of_month - 1.month,
          "currency" => "EUR",
          "billing_entity_id" => billing_entity1.id,
          "invoices_count" => 1,
          "amount_cents" => 1000.0
        }), hash_including({
          "month" => Time.current.beginning_of_month - 2.months,
          "currency" => "EUR",
          "billing_entity_id" => billing_entity1.id,
          "invoices_count" => 1,
          "amount_cents" => 3000.0
        })])
      end

      context "with pay_in_advance fees on other billing entities" do
        let(:customer1) { create(:customer, organization:, billing_entity: billing_entity1) }
        let(:customer2) { create(:customer, organization:, billing_entity: billing_entity2) }
        let(:subscription1) { create(:subscription, customer: customer1) }
        let(:subscription2) { create(:subscription, customer: customer2) }

        before do
          create(:fee, organization:, billing_entity: billing_entity1, subscription: subscription1,
            invoice: nil, pay_in_advance: true, amount_cents: 500, amount_currency: "EUR",
            created_at: 1.month.ago)
          create(:fee, organization:, billing_entity: billing_entity2, subscription: subscription2,
            invoice: nil, pay_in_advance: true, amount_cents: 9999, amount_currency: "EUR",
            created_at: 1.month.ago)
        end

        it "excludes pay_in_advance fees from other billing entities" do
          billing_entity_ids = gross_revenues.map { |r| r["billing_entity_id"] }.uniq
          expect(billing_entity_ids).to eq([billing_entity1.id])
        end
      end
    end

    def create_subscription_fee(customer:, amount_cents:, **attributes)
      create(:fee, organization:, billing_entity: billing_entity1,
        subscription: create(:subscription, organization:, customer:),
        invoice: nil, pay_in_advance: true, amount_cents:, amount_currency: "EUR", created_at: 1.month.ago, **attributes)
    end

    def create_product_fee(billing_entity:, amount_cents:, currency: "EUR")
      rate_card = create(:rate_card, :advance, organization:)
      create(
        :product_fee,
        invoice: nil,
        subscription: nil,
        organization:,
        billing_entity:,
        contract:,
        contract_rate_card: create(:contract_rate_card, organization:, contract:, rate_card:),
        rate_card_rate: create(:rate_card_rate, organization:, rate_card:),
        invoiceable_id: rate_card.product_id,
        pay_in_advance: true,
        amount_cents:,
        amount_currency: currency,
        created_at: 1.month.ago
      )
    end

    context "with the product_catalog flag off and pay_in_advance subscription fees not invoiced yet", cache: :null do
      let(:organization) { create(:organization, created_at: 3.months.ago, feature_flags: []) }
      let(:billing_entity2) { create(:billing_entity, organization:) }
      let(:subscription_customer) { create(:customer, organization:, external_id: "subscription_customer") }

      before do
        [1000, 2000, 3500].each { create_subscription_fee(customer: subscription_customer, amount_cents: it) }
      end

      context "when filtering by external_customer_id" do
        let(:args) { {external_customer_id: subscription_customer.external_id} }

        before do
          create_subscription_fee(customer: create(:customer, organization:), amount_cents: 9000)
          create_subscription_fee(customer: subscription_customer, amount_cents: 400).discard!
          create_subscription_fee(customer: subscription_customer, amount_cents: 600, invoice: create(:invoice, organization:))

          other_organization = create(:organization)
          create(:fee, organization: other_organization, billing_entity: other_organization.default_billing_entity,
            subscription: create(:subscription, organization: other_organization,
              customer: create(:customer, organization: other_organization, external_id: subscription_customer.external_id)),
            invoice: nil, pay_in_advance: true, amount_cents: 800, amount_currency: "EUR", created_at: 1.month.ago)
        end

        it "sums the fees of every subscription of the customer only" do
          expect(gross_revenues).to match_array([hash_including({
            "month" => Time.current.beginning_of_month - 1.month,
            "currency" => "EUR",
            "billing_entity_id" => billing_entity1.id,
            "invoices_count" => 0,
            # 1000 + 2000 + 3500. Left out: 9000 (another customer), 400 (deleted), 600 (invoiced), 800 (another organization)
            "amount_cents" => 6500.0
          })])
        end
      end

      context "with a contract fee of the customer" do
        let(:args) { {external_customer_id: subscription_customer.external_id} }
        let(:contract) { create(:contract, organization:, customer: subscription_customer) }

        before { create_product_fee(billing_entity: billing_entity1, amount_cents: 500) }

        it "leaves it out" do
          expect(gross_revenues).to match_array([hash_including({
            "billing_entity_id" => billing_entity1.id,
            "amount_cents" => 6500.0 # 1000 + 2000 + 3500, without the 500 contract fee
          })])
        end
      end
    end

    context "with the product_catalog flag on and pay_in_advance product fees not invoiced yet", cache: :null do
      let(:organization) { create(:organization, created_at: 3.months.ago, feature_flags: ["product_catalog"]) }
      let(:billing_entity2) { create(:billing_entity, organization:) }
      let(:contract_customer) { create(:customer, organization:, external_id: "contract_customer") }
      let(:contract) { create(:contract, organization:, customer: contract_customer) }

      before do
        create_product_fee(billing_entity: billing_entity1, amount_cents: 500)
        create_product_fee(billing_entity: billing_entity2, amount_cents: 700)
      end

      context "with a subscription fee of the customer" do
        let(:args) { {external_customer_id: contract_customer.external_id} }

        before { create_subscription_fee(customer: contract_customer, amount_cents: 900) }

        it "leaves it out" do
          expect(gross_revenues).to match_array([
            hash_including({"billing_entity_id" => billing_entity1.id, "amount_cents" => 500.0}), # without the 900 subscription fee
            hash_including({"billing_entity_id" => billing_entity2.id, "amount_cents" => 700.0})
          ])
        end
      end

      context "without filters" do
        let(:args) { {} }

        it "includes the product fees" do
          expect(gross_revenues).to include(hash_including({
            "month" => Time.current.beginning_of_month - 1.month,
            "currency" => "EUR",
            "billing_entity_id" => billing_entity1.id,
            "invoices_count" => 1,
            "amount_cents" => 1500.0
          }), hash_including({
            "month" => Time.current.beginning_of_month - 1.month,
            "currency" => "EUR",
            "billing_entity_id" => billing_entity2.id,
            "invoices_count" => 1,
            "amount_cents" => 2700.0
          }))
        end
      end

      context "when filtering by billing_entity_id" do
        let(:args) { {billing_entity_id: billing_entity2.id} }

        it "returns the product fees of the billing entity only" do
          expect(gross_revenues).to include(hash_including({
            "month" => Time.current.beginning_of_month - 1.month,
            "billing_entity_id" => billing_entity2.id,
            "amount_cents" => 2700.0
          }))
          expect(gross_revenues.map { it["billing_entity_id"] }.uniq).to eq([billing_entity2.id])
        end
      end

      context "when filtering by external_customer_id" do
        let(:args) { {external_customer_id: contract_customer.external_id} }

        it "returns the product fees of the contract customer" do
          expect(gross_revenues).to match_array([hash_including({
            "month" => Time.current.beginning_of_month - 1.month,
            "currency" => "EUR",
            "billing_entity_id" => billing_entity1.id,
            "invoices_count" => 0,
            "amount_cents" => 500.0
          }), hash_including({
            "month" => Time.current.beginning_of_month - 1.month,
            "currency" => "EUR",
            "billing_entity_id" => billing_entity2.id,
            "invoices_count" => 0,
            "amount_cents" => 700.0
          })])
        end
      end

      context "with a deleted product fee" do
        let(:args) { {external_customer_id: contract_customer.external_id} }

        before { create_product_fee(billing_entity: billing_entity1, amount_cents: 900).discard! }

        it "leaves it out" do
          expect(gross_revenues).to include(hash_including({
            "billing_entity_id" => billing_entity1.id,
            "amount_cents" => 500.0
          }))
        end
      end

      context "when filtering by currency" do
        let(:args) { {currency: "USD"} }

        before { create_product_fee(billing_entity: billing_entity1, amount_cents: 300, currency: "USD") }

        it "returns the product fees in the currency only" do
          expect(gross_revenues).to match_array([hash_including({
            "month" => Time.current.beginning_of_month - 1.month,
            "currency" => "USD",
            "billing_entity_id" => billing_entity1.id,
            "amount_cents" => 300.0
          })])
        end
      end
    end
  end

  describe ".expire_cache_for_customer", cache: :redis do
    subject(:expire_cache) { described_class.expire_cache_for_customer(organization_id, external_customer_id) }

    let(:organization_id) { SecureRandom.uuid }
    let(:external_customer_id) { "customer_01" }
    let(:version_key) { described_class.cache_version_key(organization_id, external_customer_id) }

    before { allow(Rails.cache).to receive(:delete_matched).and_call_original }

    it "bumps the stored version token" do
      initial_version = described_class.cache_version(organization_id, external_customer_id)

      travel 1.second do
        expire_cache
      end

      expect(Rails.cache.read(version_key, raw: true)).not_to eq(initial_version)
    end

    it "does not scan the keyspace" do
      expire_cache

      expect(Rails.cache).not_to have_received(:delete_matched)
    end
  end
end
