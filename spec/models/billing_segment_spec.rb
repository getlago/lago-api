# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingSegment do
  describe "construction" do
    it "matches the legacy decimal column coercion for a schedule Float" do
      ratio = 20.fdiv(30)
      segment = described_class.new(proration_ratio: ratio)

      expect(segment.proration_ratio).to eq(BigDecimal("0.6666666667"))
    end

    it "applies the legacy decimal column coercion to later assignments" do
      ratio = 20.fdiv(30)
      segment = described_class.new

      segment.proration_ratio = ratio

      expect(segment.proration_ratio).to eq(BigDecimal("0.6666666667"))
    end

    it "retains association objects, named values, and serializable association ids without persistence" do
      contract_rate_card = build(:contract_rate_card)
      rate = build(:rate_card_rate, rate_card: contract_rate_card.rate_card)
      segment = build(:billing_segment, organization: contract_rate_card.organization,
        customer: contract_rate_card.contract.customer, contract: contract_rate_card.contract,
        contract_rate_card:, rate_card_rate: rate)

      expect(segment).to have_attributes(
        organization: contract_rate_card.organization,
        contract: contract_rate_card.contract,
        customer: contract_rate_card.contract.customer,
        contract_rate_card:,
        billable_metric_code: contract_rate_card.rate_card.product.billable_metric&.code,
        rate_card_rate: rate,
        rate_card_rate_id: rate.id,
        currency: contract_rate_card.rate_card.currency
      )
      expect(segment.attributes).to include("rate_card_rate_id" => rate.id, "started_at" => segment.started_at)
      expect(segment).not_to respond_to(:save, :reload, :persisted?)
    end
  end

  describe ".from_attributes" do
    let(:contract) { create(:contract) }
    let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:) }
    let(:organization) { contract.organization }
    let(:customer) { contract.customer }
    let(:rate_card_rate) { create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card) }
    let(:rate_override) { create(:rate_override, organization:) }
    let(:pricing_unit) { create(:pricing_unit, organization:) }
    let(:other_contract_organization) { create(:organization) }
    let(:other_rate_override_organization) { create(:organization) }
    let(:other_contract) { create(:contract, organization: other_contract_organization) }
    let(:other_rate_override) { create(:rate_override, organization: other_rate_override_organization) }
    let(:attributes) do
      {
        "organization_id" => organization.id,
        "customer_id" => customer.id,
        "contract_id" => contract_rate_card.contract_id,
        "contract_rate_card_id" => contract_rate_card.id,
        "rate_card_rate_id" => rate_card_rate.id,
        "rate_override_id" => rate_override.id,
        "pricing_unit_id" => pricing_unit.id,
        "rate_properties" => {"amount" => "12.50"},
        "currency" => "USD",
        "proration_ratio" => "0.3750000000",
        "billable_metric_code" => "captured_metric"
      }
    end

    it "hydrates a non-persisted segment and preserves captured values and association ids" do
      segment = described_class.from_attributes(attributes)

      expect(segment).to have_attributes(
        organization:, customer:, contract: contract_rate_card.contract, contract_rate_card:,
        rate_card_rate:, rate_override:, pricing_unit:, rate_properties: {"amount" => "12.50"},
        currency: "USD", proration_ratio: BigDecimal("0.3750000000"), billable_metric_code: "captured_metric",
        rate_card_rate_id: rate_card_rate.id, rate_override_id: rate_override.id, pricing_unit_id: pricing_unit.id
      )
      expect(segment).not_to respond_to(:save, :reload, :persisted?)
    end

    context "with an old queued payload of a discarded card captured in another timezone" do
      let(:customer) { contract.customer.tap { it.update!(timezone: "America/New_York") } }
      let(:contract_rate_card) do
        create(:contract_rate_card, organization:, contract:, billing_timezone: "UTC", deleted_at: Time.current)
      end
      let(:payload) do
        attributes.merge(
          "started_at" => Time.utc(2026, 2, 1), "ended_at" => described_class.inclusive_end(Time.utc(2026, 2, 10, 3))
        )
      end

      it "prices on the calendar of the reloaded card" do
        segment = described_class.from_attributes(payload)

        expect(segment.contract_rate_card).to eq(contract_rate_card)
        # UTC opening dates Feb 1 and Feb 11, not the 9 days of New York (Feb 1 and Feb 10)
        expect(segment.duration_in_days).to eq(10)
      end
    end

    it "accepts symbol keys without mutating the input and hydrates absent optional associations as nil" do
      attributes = self.attributes.symbolize_keys
      attributes.merge!(rate_card_rate_id: nil, rate_override_id: nil, pricing_unit_id: nil)
      original_attributes = attributes.deep_dup

      segment = described_class.from_attributes(attributes)

      expect(attributes).to eq(original_attributes)
      expect(segment).to have_attributes(rate_card_rate: nil, rate_override: nil, pricing_unit: nil)
    end

    it "falls back to the related metric code for legacy attributes without a captured code" do
      attributes = self.attributes.except("billable_metric_code")

      segment = described_class.from_attributes(attributes)

      expect(segment.billable_metric_code).to eq(contract_rate_card.rate_card.product.billable_metric&.code)
    end

    it "rejects associations outside the organization and missing required keys" do
      attributes = self.attributes.merge("contract_id" => other_contract.id)

      expect { described_class.from_attributes(attributes) }.to raise_error(ActiveRecord::RecordNotFound)
      expect { described_class.from_attributes(self.attributes.except("customer_id")) }.to raise_error(KeyError)
    end

    it "rejects a rate override from another organization" do
      expect { described_class.from_attributes(attributes.merge("rate_override_id" => other_rate_override.id)) }
        .to raise_error(ActiveRecord::RecordNotFound)
    end
  end

  describe "pricing and period helpers" do
    def card_for(customer, billing_timezone: nil)
      build(:contract_rate_card, billing_timezone:, contract: build(:contract, customer:))
    end

    describe "#duration_in_days" do
      it "uses inclusive end semantics and the timezone of a legacy card's customer" do
        customer = build(:customer, timezone: "Europe/Paris")
        segment = described_class.new(customer:, contract_rate_card: card_for(customer),
          started_at: Time.utc(2026, 2, 28, 23), ended_at: described_class.inclusive_end(Time.utc(2026, 3, 31, 22)))

        expect(segment.duration_in_days).to eq(31)
      end

      it "counts an end-of-day value at nanosecond precision as the exclusive midnight" do
        customer = build(:customer, timezone: "UTC")
        segment = described_class.new(customer:, contract_rate_card: card_for(customer),
          started_at: Time.utc(2026, 8, 1),
          ended_at: Time.utc(2026, 8, 30, 23, 59, 59, 999_999) + Rational(999, 1_000_000_000))

        expect(segment.duration_in_days).to eq(30)
      end

      context "when the card captured another timezone than the customer's current one" do
        # Terminated at Feb 10 03:00Z: Feb 10 22:00 the day before in New York.
        let(:customer) { build(:customer, timezone: "America/New_York") }
        let(:started_at) { Time.utc(2026, 2, 1) }
        let(:ended_at) { described_class.inclusive_end(Time.utc(2026, 2, 10, 3)) }

        it "counts the days on the card's calendar" do
          segment = described_class.new(customer:, contract_rate_card: card_for(customer, billing_timezone: "UTC"),
            started_at:, ended_at:)

          # UTC opening dates Feb 1 and Feb 11 (03:00 is part-way through Feb 10): 11 - 1 = 10 days
          expect(segment.duration_in_days).to eq(10)
        end

        it "falls back to the customer's timezone for a legacy card" do
          segment = described_class.new(customer:, contract_rate_card: card_for(customer), started_at:, ended_at:)

          # New York opening dates Feb 1 (Jan 31 19:00) and Feb 10 (Feb 9 22:00): 10 - 1 = 9 days
          expect(segment.duration_in_days).to eq(9)
        end
      end
    end

    describe "#elapsed_period_ratio" do
      it "measures elapsed progress independently from service proration" do
        customer = build(:customer, timezone: "UTC")
        segment = described_class.new(customer:, contract_rate_card: card_for(customer),
          started_at: Time.zone.parse("2026-08-20"), ended_at: described_class.inclusive_end(Time.zone.parse("2026-08-30")),
          cycle_started_at: Time.zone.parse("2026-08-01"), proration_ratio: 0.5)

        expect(segment.elapsed_period_ratio(at: Time.zone.parse("2026-08-21"))).to eq(2.fdiv(10))
        expect(segment.proration_ratio).to eq(0.5)
      end

      context "when the card captured another timezone than the customer's current one" do
        let(:customer) { build(:customer, timezone: "America/New_York") }
        let(:started_at) { Time.utc(2026, 2, 1) }
        let(:ended_at) { described_class.inclusive_end(Time.utc(2026, 2, 10, 3)) }
        let(:at) { Time.utc(2026, 2, 3, 2) }

        it "measures progress on the card's calendar" do
          segment = described_class.new(customer:, contract_rate_card: card_for(customer, billing_timezone: "UTC"),
            started_at:, ended_at:)

          # UTC: Feb 1, 2 and 3 passed out of the 10 days Feb 1..Feb 10
          expect(segment.elapsed_period_ratio(at:)).to eq(3.fdiv(10))
        end

        it "falls back to the customer's timezone for a legacy card" do
          segment = described_class.new(customer:, contract_rate_card: card_for(customer), started_at:, ended_at:)

          # New York: Jan 31, Feb 1 and 2 (Feb 2 21:00) passed out of the 9 days counted from Jan 31 to Feb 9
          expect(segment.elapsed_period_ratio(at:)).to eq(3.fdiv(9))
        end
      end
    end

    describe "#priced_product_filter_ids" do
      let(:organization) { create(:organization) }
      let(:customer) { create(:customer, organization:, timezone: "America/New_York") }
      let(:contract) { create(:contract, organization:, customer:) }
      let(:product) { create(:product, organization:) }
      let(:billing_timezone) { "UTC" }
      let(:contract_rate_card) do
        create(:contract_rate_card, organization:, contract:, billing_timezone:, effective_date: Date.new(2026, 2, 1),
          rate_card: create(:rate_card, organization:, product:))
      end
      let(:filter_card_on_jan31) do
        create(:contract_rate_card, organization:, contract:, effective_date: Date.new(2026, 1, 31),
          rate_card: create(:rate_card, :with_filter, organization:, product:))
      end
      let(:filter_card_on_feb15) do
        create(:contract_rate_card, organization:, contract:, effective_date: Date.new(2026, 2, 15),
          rate_card: create(:rate_card, :with_filter, organization:, product:))
      end
      let(:segment) do
        described_class.new(organization:, customer:, contract:, contract_rate_card:,
          started_at: Time.utc(2026, 2, 1), ended_at: described_class.inclusive_end(Time.utc(2026, 3, 1)))
      end

      before do
        filter_card_on_jan31
        filter_card_on_feb15
      end

      it "reads the effective dates of the card's calendar" do
        # UTC dates Feb 1..Feb 28: the Jan 31 filter is outside
        expect(segment.priced_product_filter_ids).to contain_exactly(filter_card_on_feb15.rate_card.product_filter_id)
      end

      context "with a legacy card" do
        let(:billing_timezone) { nil }

        it "falls back to the customer's timezone" do
          # Feb 1 00:00Z is Jan 31 19:00 in New York: dates Jan 31..Feb 28
          expect(segment.priced_product_filter_ids).to match_array(
            [filter_card_on_jan31, filter_card_on_feb15].map { it.rate_card.product_filter_id }
          )
        end
      end
    end

    describe "#rate" do
      it "prefers a rate override" do
        override = build(:rate_override)
        segment = described_class.new(rate_card_rate: build(:rate_card_rate), rate_override: override)

        expect(segment.rate).to eq(override)
      end
    end

    describe "#prorated_min_amount_cents" do
      it "keeps fractional cents unrounded" do
        rate = build(:rate_card_rate, min_amount_cents: 1_001)
        segment = described_class.new(rate_card_rate: rate, currency: "USD", proration_ratio: 0.5)

        expect(segment.prorated_min_amount_cents).to eq(BigDecimal("500.5"))
      end
    end
  end

  describe "#priced_product_filter_ids" do
    let(:customer) { create(:customer, timezone: "UTC") }
    let(:organization) { customer.organization }
    let(:contract) { create(:contract, organization:, customer:) }
    let(:product) { create(:product, organization:) }
    let(:eu_filter) { create(:product_filter, organization:, product:) }
    let(:us_filter) { create(:product_filter, organization:, product:) }

    def priced_card(product_filter, card_product: product, effective_date: Date.new(2026, 8, 1))
      rate_card = create(:rate_card, organization:, product: card_product, product_filter:)
      create(:contract_rate_card, organization:, contract:, rate_card:, effective_date:)
    end

    def segment_for(contract_rate_card)
      described_class.new(customer:, contract:, contract_rate_card:,
        started_at: Time.utc(2026, 8, 1), ended_at: described_class.inclusive_end(Time.utc(2026, 9, 1)))
    end

    it "returns the filters the contract prices for the segment's product within its dates" do
      other_filter = create(:product_filter, organization:)
      eu_card = priced_card(eu_filter)
      priced_card(us_filter, effective_date: Date.new(2026, 9, 2))
      priced_card(nil)
      priced_card(other_filter, card_product: other_filter.product)

      expect(segment_for(eu_card).priced_product_filter_ids).to contain_exactly(eu_filter.id)
    end

    it "queries once for the segments of one product and period" do
      eu_segment = segment_for(priced_card(eu_filter))
      us_segment = segment_for(priced_card(us_filter))

      expect(eu_segment.priced_product_filter_ids).to contain_exactly(eu_filter.id, us_filter.id)
      expect(capture_sql { expect(us_segment.priced_product_filter_ids).to contain_exactly(eu_filter.id, us_filter.id) }).to be_empty
    end
  end
end
