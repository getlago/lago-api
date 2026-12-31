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

    describe "#usage_started_at" do
      subject(:usage_started_at) { segment.usage_started_at }

      let(:recurring) { false }
      let(:contract_started_at) { Time.utc(2026, 12, 28, 19) }
      let(:started_at) { Time.utc(2026, 12, 28, 5) }
      let(:contract) { build(:contract, started_at: contract_started_at) }
      let(:billable_metric) { build(:sum_billable_metric, recurring:) }
      let(:rate_card) { build(:rate_card, product: build(:product, :metered, billable_metric:)) }
      let(:segment) do
        described_class.new(contract:, contract_rate_card: build(:contract_rate_card, contract:, rate_card:), started_at:)
      end

      it "is the contract's start when it falls during the first day" do
        expect(usage_started_at).to eq(contract_started_at)
      end

      context "when the contract starts inside a millisecond" do
        let(:contract_started_at) { Time.utc(2026, 12, 28, 19, 0, Rational(123_456, 1_000_000)) }

        it "includes the events dated to that millisecond" do
          expect(usage_started_at).to eq(Time.utc(2026, 12, 28, 19, 0, Rational(123, 1_000)))
        end
      end

      context "when the segment starts after the contract" do
        let(:started_at) { Time.utc(2027, 1, 28, 5) }

        it "is the segment's start" do
          expect(usage_started_at).to eq(started_at)
        end
      end

      context "when the contract has no start" do
        let(:contract_started_at) { nil }

        it "is the segment's start" do
          expect(usage_started_at).to eq(started_at)
        end
      end

      context "with a recurring metric" do
        let(:recurring) { true }

        it "is the segment's start" do
          expect(usage_started_at).to eq(started_at)
        end
      end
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

  describe "#priced_product_filters" do
    let(:customer) { create(:customer, timezone: "Europe/Paris") }
    let(:organization) { customer.organization }
    let(:contract) { create(:contract, organization:, customer:) }
    let(:product) { create(:product, organization:) }
    let(:eu_filter) { create(:product_filter, organization:, product:) }
    let(:us_filter) { create(:product_filter, organization:, product:) }

    def priced_card(product_filter, card_product: product, effective_date: Date.new(2026, 8, 1),
      rate_from: Time.utc(2026, 1, 1), billing_timezone: nil)
      rate_card = create(:rate_card, organization:, product: card_product, product_filter:)
      create(:rate_card_rate, organization:, rate_card:, effective_from: rate_from) if rate_from
      create(:contract_rate_card, organization:, contract:, rate_card:, effective_date:, billing_timezone:)
    end

    def segment_for(contract_rate_card)
      described_class.new(customer:, contract:, contract_rate_card:,
        started_at: Time.utc(2026, 8, 1), ended_at: described_class.inclusive_end(Time.utc(2026, 9, 1)))
    end

    it "returns the filters the contract prices for the segment's product, with the windows it prices them in" do
      other_filter = create(:product_filter, organization:)
      late_filter = create(:product_filter, organization:, product:)
      removed_filter = create(:product_filter, organization:, product:)
      eu_card = priced_card(eu_filter, effective_date: Date.new(2026, 7, 1))
      priced_card(us_filter, effective_date: Date.new(2026, 8, 10))
      priced_card(us_filter, effective_date: Date.new(2026, 8, 20))
      priced_card(late_filter, effective_date: Date.new(2026, 9, 2))
      priced_card(removed_filter).discard!
      priced_card(nil)
      priced_card(other_filter, card_product: other_filter.product)

      expect(segment_for(eu_card).priced_product_filters).to eq(
        eu_filter.id => [[Time.utc(2026, 8, 1), nil]],
        us_filter.id => [[Time.utc(2026, 8, 9, 22), nil]] # Aug 10 in Paris, its two versions pricing back to back
      )
    end

    context "when sibling cards use different billing calendars" do
      subject(:windows) { segment_for(utc_card).priced_product_filters }

      let(:utc_card) { priced_card(eu_filter, billing_timezone: "UTC") }
      let(:effective_date) { Date.new(2026, 8, 10) }

      context "with a legacy sibling and a Tokyo sibling" do
        let(:legacy_filter) { create(:product_filter, organization:, product:) }

        before do
          priced_card(legacy_filter, effective_date:)
          priced_card(us_filter, effective_date:, billing_timezone: "Asia/Tokyo")
        end

        it "starts each sibling's window at midnight in its own timezone or the customer's fallback" do
          expect(windows).to eq(
            eu_filter.id => [[Time.utc(2026, 8, 1), nil]],
            legacy_filter.id => [[Time.utc(2026, 8, 9, 22), nil]], # Aug 10 in Paris
            us_filter.id => [[Time.utc(2026, 8, 9, 15), nil]] # Aug 10 in Tokyo
          )
        end
      end

      context "when two versions of a sibling share an effective date" do
        before do
          travel_to(Time.utc(2026, 7, 1)) do
            priced_card(us_filter, effective_date:, billing_timezone: "UTC", rate_from: Time.utc(2026, 8, 12))
          end
          travel_to(Time.utc(2026, 7, 2)) do
            priced_card(us_filter, effective_date:, billing_timezone: "Asia/Tokyo")
          end
        end

        it "ends the Tokyo window when the UTC version takes over, even though the Tokyo card was created later" do
          # The UTC version starts on Aug 10 but cannot price the filter until its first rate on Aug 12.
          expect(windows.fetch(us_filter.id)).to eq(
            [[Time.utc(2026, 8, 9, 15), Time.utc(2026, 8, 10)], [Time.utc(2026, 8, 12), nil]]
          )
        end
      end
    end

    it "leaves out the parts where the version in effect has no rate yet" do
      eu_card = priced_card(eu_filter)
      priced_card(us_filter, effective_date: Date.new(2026, 7, 1))
      priced_card(us_filter, effective_date: Date.new(2026, 8, 10), rate_from: Time.utc(2026, 8, 20))

      # The Jul 1 version prices until the Aug 10 one takes over at midnight in Paris, which only prices from its first rate
      expect(segment_for(eu_card).priced_product_filters[us_filter.id])
        .to eq([[Time.utc(2026, 8, 1), Time.utc(2026, 8, 9, 22)], [Time.utc(2026, 8, 20), nil]])
    end

    it "leaves out the filter after a version without any rate takes over" do
      eu_card = priced_card(eu_filter)
      priced_card(us_filter, effective_date: Date.new(2026, 7, 1))
      priced_card(us_filter, effective_date: Date.new(2026, 8, 10), rate_from: nil)

      expect(segment_for(eu_card).priced_product_filters[us_filter.id]).to eq([[Time.utc(2026, 8, 1), Time.utc(2026, 8, 9, 22)]])
    end

    it "prices a filter from the last version created for a day" do
      eu_card = priced_card(eu_filter)
      priced_card(us_filter, effective_date: Date.new(2026, 8, 10))
      priced_card(us_filter, effective_date: Date.new(2026, 8, 10), rate_from: nil)

      expect(segment_for(eu_card).priced_product_filters).not_to have_key(us_filter.id)
    end

    it "prices a filter from its card's first rate when it starts later, and not without a rate" do
      eu_card = priced_card(eu_filter, rate_from: Time.utc(2026, 8, 15))
      priced_card(us_filter, rate_from: nil)

      expect(segment_for(priced_card(create(:product_filter, organization:, product:))).priced_product_filters)
        .to include(eu_filter.id => [[Time.utc(2026, 8, 15), nil]])
      expect(segment_for(eu_card).priced_product_filters).not_to have_key(us_filter.id)
    end

    it "prices the segment's own filter over the whole segment" do
      us_card = priced_card(us_filter, effective_date: Date.new(2026, 8, 10))

      expect(segment_for(us_card).priced_product_filters).to eq(us_filter.id => [[Time.utc(2026, 8, 1), nil]])
    end

    it "queries once for the segments of one product and period" do
      eu_segment = segment_for(priced_card(eu_filter))
      us_segment = segment_for(priced_card(us_filter))

      expect(eu_segment.priced_product_filters.keys).to contain_exactly(eu_filter.id, us_filter.id)
      expect(capture_sql { expect(us_segment.priced_product_filters.keys).to contain_exactly(eu_filter.id, us_filter.id) }).to be_empty
    end
  end

  describe "#backdated_product_filters" do
    let(:customer) { create(:customer, timezone: "UTC") }
    let(:organization) { customer.organization }
    let(:contract) { create(:contract, organization:, customer:) }
    let(:product) { create(:product, organization:) }
    let(:eu_filter) { create(:product_filter, organization:, product:) }
    let(:us_filter) { create(:product_filter, organization:, product:) }
    let(:august) { [Time.utc(2026, 8, 1), Time.utc(2026, 9, 1)] }

    def card_added(product_filter, at:, effective_date: Date.new(2026, 7, 1), billing_timing: :arrears, rate_from: Time.utc(2026, 1, 1))
      rate_card = create(:rate_card, organization:, product:, product_filter:, billing_timing:)
      create(:rate_card_rate, organization:, rate_card:, effective_from: rate_from) if rate_from
      create(:contract_rate_card, organization:, contract:, rate_card:, effective_date:, added_to_active_contract_at: at)
    end

    def segment_for(contract_rate_card, period: august)
      described_class.new(customer:, contract:, contract_rate_card:, started_at: period.first, ended_at: described_class.inclusive_end(period.last))
    end

    it "returns the parts of the segment between the start of each card and its addition, with its rank" do
      added_at = Time.utc(2026, 8, 20, 10)
      eu_card = card_added(eu_filter, at: added_at)
      card_added(us_filter, at: Time.utc(2026, 9, 5), effective_date: Date.new(2026, 8, 10), billing_timing: :advance)

      expect(segment_for(eu_card).backdated_product_filters).to eq(
        eu_filter.id => [[Time.utc(2026, 8, 1), added_at, [0, added_at.to_r]]],
        us_filter.id => [[Time.utc(2026, 8, 10), nil, [1, Time.utc(2026, 9, 5).to_r]]]
      )
    end

    it "starts at the first rate, and leaves out a card without a rate, starting later or there from the start" do
      eu_card = card_added(eu_filter, at: nil)
      card_added(us_filter, at: Time.utc(2026, 8, 20), rate_from: Time.utc(2026, 8, 5))
      card_added(create(:product_filter, organization:, product:), at: Time.utc(2026, 8, 20), rate_from: nil)
      card_added(create(:product_filter, organization:, product:), at: Time.utc(2026, 8, 20), effective_date: Date.new(2026, 8, 25))

      expect(segment_for(eu_card).backdated_product_filters).to eq(
        us_filter.id => [[Time.utc(2026, 8, 5), Time.utc(2026, 8, 20), [0, Time.utc(2026, 8, 20).to_r]]]
      )
    end

    it "covers the segment of its own card before its addition, and none of a later one" do
      added_at = Time.utc(2026, 9, 5)
      eu_card = card_added(eu_filter, at: added_at, effective_date: Date.new(2026, 8, 10))

      expect(segment_for(eu_card).backdated_product_filters).to eq(eu_filter.id => [[Time.utc(2026, 8, 1), nil, [0, added_at.to_r]]])
      expect(segment_for(eu_card, period: [Time.utc(2026, 10, 1), Time.utc(2026, 11, 1)]).backdated_product_filters).to eq({})
    end

    it "shares the contract's hashes across its segments when their own windows are already in them" do
      added_at = Time.utc(2026, 9, 5)
      segments = [eu_filter, us_filter].map { card_added(it, at: added_at) }.map { segment_for(it) }

      expect(segments.first.backdated_product_filters.keys).to contain_exactly(eu_filter.id, us_filter.id)
      expect(segments.first.backdated_product_filters).to equal(segments.last.backdated_product_filters)
      # Neither card prices its filter in August, so there is none to leave out.
      expect(segments.first.priced_product_filters).to eq({})
      expect(segments.first.priced_product_filters).to equal(segments.last.priced_product_filters)
    end

    it "changes the segment's pricing only when it starts or ends inside it" do
      eu_card = card_added(eu_filter, at: nil)
      card_added(us_filter, at: Time.utc(2026, 9, 5))

      expect(segment_for(eu_card)).not_to be_product_filter_pricing_changes

      card_added(create(:product_filter, organization:, product:), at: Time.utc(2026, 9, 5), effective_date: Date.new(2026, 8, 10))
      contract_again = Contract.find(contract.id)
      segment = described_class.new(customer:, contract: contract_again, contract_rate_card: eu_card,
        started_at: august.first, ended_at: described_class.inclusive_end(august.last))

      expect(segment).to be_product_filter_pricing_changes
    end
  end

  describe "#priced_product_filter_ids" do
    let(:customer) { create(:customer, timezone: "UTC") }
    let(:organization) { customer.organization }
    let(:contract) { create(:contract, organization:, customer:) }
    let(:product) { create(:product, organization:) }
    let(:eu_filter) { create(:product_filter, organization:, product:) }
    let(:us_filter) { create(:product_filter, organization:, product:) }

    it "returns every filter priced at the segment's end" do
      eu_card = create(:contract_rate_card, organization:, contract:, effective_date: Date.new(2026, 7, 1),
        rate_card: create(:rate_card, :with_rate, organization:, product:, product_filter: eu_filter))
      create(:contract_rate_card, organization:, contract:, effective_date: Date.new(2026, 8, 10),
        rate_card: create(:rate_card, :with_rate, organization:, product:, product_filter: us_filter))
      segment = described_class.new(customer:, contract:, contract_rate_card: eu_card,
        started_at: Time.utc(2026, 8, 1), ended_at: described_class.inclusive_end(Time.utc(2026, 9, 1)))

      expect(segment.priced_product_filter_ids).to contain_exactly(eu_filter.id, us_filter.id)
    end

    it "leaves out a filter whose version in effect at the segment's end has no rate yet" do
      eu_card = create(:contract_rate_card, organization:, contract:, effective_date: Date.new(2026, 7, 1),
        rate_card: create(:rate_card, :with_rate, organization:, product:, product_filter: eu_filter))
      create(:contract_rate_card, organization:, contract:, effective_date: Date.new(2026, 7, 1),
        rate_card: create(:rate_card, :with_rate, organization:, product:, product_filter: us_filter))
      create(:contract_rate_card, organization:, contract:, effective_date: Date.new(2026, 8, 20),
        rate_card: create(:rate_card, :with_rate, organization:, product:, product_filter: us_filter, rate_effective_from: Time.utc(2026, 9, 10)))
      segment = described_class.new(customer:, contract:, contract_rate_card: eu_card,
        started_at: Time.utc(2026, 8, 1), ended_at: described_class.inclusive_end(Time.utc(2026, 9, 1)))

      expect(segment.priced_product_filter_ids).to contain_exactly(eu_filter.id)
    end
  end

  describe "#product_filter_pricing_changes?" do
    subject(:changes) { segment.product_filter_pricing_changes? }

    let(:customer) { create(:customer, timezone: "UTC") }
    let(:organization) { customer.organization }
    let(:contract) { create(:contract, organization:, customer:) }
    let(:product) { create(:product, organization:) }
    let(:eu_card) do
      create(:contract_rate_card, organization:, contract:, effective_date: Date.new(2026, 8, 1),
        rate_card: create(:rate_card, :with_rate, organization:, product:, product_filter: create(:product_filter, organization:, product:)))
    end
    let(:us_filter) { create(:product_filter, organization:, product:) }
    let(:us_effective_date) { Date.new(2026, 7, 1) }
    let(:segment) do
      described_class.new(customer:, contract:, contract_rate_card: eu_card,
        started_at: Time.utc(2026, 8, 1), ended_at: described_class.inclusive_end(Time.utc(2026, 9, 1)))
    end

    before do
      create(:contract_rate_card, organization:, contract:, effective_date: us_effective_date,
        rate_card: create(:rate_card, :with_rate, organization:, product:, product_filter: us_filter))
    end

    it { is_expected.to be(false) }

    context "when a card starts to price a filter during the segment" do
      let(:us_effective_date) { Date.new(2026, 8, 10) }

      it { is_expected.to be(true) }
    end

    context "when a new version without a rate yet takes over a filter during the segment" do
      before do
        create(:contract_rate_card, organization:, contract:, effective_date: Date.new(2026, 8, 15),
          rate_card: create(:rate_card, :with_rate, organization:, product:, product_filter: us_filter, rate_effective_from: Time.utc(2026, 9, 10)))
      end

      it { is_expected.to be(true) }
    end

    context "when a card starts to price a filter after the segment" do
      let(:us_effective_date) { Date.new(2026, 9, 1) }

      it { is_expected.to be(false) }
    end
  end
end
