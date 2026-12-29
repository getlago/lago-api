# frozen_string_literal: true

require "rails_helper"

RSpec.describe ContractRateCards::SelectEffectiveService do
  subject(:selected_cards) { described_class.call!(contract_rate_cards:, at:).contract_rate_cards }

  let(:organization) { build_stubbed(:organization) }
  let(:customer) { build_stubbed(:customer, organization:, timezone: "UTC") }
  let(:contract) { build_stubbed(:contract, organization:, customer:) }
  let(:api_calls) { build_stubbed(:product, organization:) }
  let(:seats) { build_stubbed(:product, :fixed, organization:) }
  let(:api_calls_rate_card) { build_stubbed(:rate_card, organization:, product: api_calls) }
  let(:seats_rate_card) { build_stubbed(:rate_card, organization:, product: seats) }

  let(:api_calls_january) { card(api_calls_rate_card, Date.new(2027, 1, 1)) }
  let(:api_calls_february) { card(api_calls_rate_card, Date.new(2027, 2, 1)) }
  let(:seats_january) { card(seats_rate_card, Date.new(2027, 1, 10)) }
  let(:contract_rate_cards) { [api_calls_january, api_calls_february, seats_january] }
  let(:at) { Time.utc(2027, 1, 15, 12) }

  def card(rate_card, effective_date, contract: self.contract, created_at: Time.zone.parse("2026-12-01"), id: SecureRandom.uuid, billing_timezone: nil)
    build_stubbed(:contract_rate_card, organization:, contract:, rate_card:, effective_date:, created_at:, id:, billing_timezone:)
  end

  it "selects, for each product, the latest version that started on or before the instant" do
    expect(selected_cards).to contain_exactly(api_calls_january, seats_january)
  end

  context "when the instant is the later version's start" do
    let(:at) { Time.utc(2027, 2, 1) }

    it "selects the later version" do
      expect(selected_cards).to contain_exactly(api_calls_february, seats_january)
    end
  end

  context "when every version of a product starts after the instant" do
    let(:at) { Time.utc(2027, 1, 5) }

    it "leaves that product out" do
      expect(selected_cards).to eq([api_calls_january])
    end
  end

  context "when the cards are not ordered" do
    let(:api_calls_december) { card(api_calls_rate_card, Date.new(2026, 12, 1)) }
    let(:contract_rate_cards) { [api_calls_february, api_calls_january, api_calls_december, seats_january] }

    it "still selects the effective version" do
      expect(selected_cards).to contain_exactly(api_calls_january, seats_january)
    end
  end

  context "with cards of the same product on different product filters" do
    let(:product_filter) { build_stubbed(:product_filter, organization:, product: api_calls) }
    let(:filtered_rate_card) { build_stubbed(:rate_card, organization:, product: api_calls, product_filter:) }
    let(:filtered_january) { card(filtered_rate_card, Date.new(2027, 1, 1)) }
    let(:contract_rate_cards) { [api_calls_january, filtered_january] }

    it "selects a version for each filter" do
      expect(selected_cards).to contain_exactly(api_calls_january, filtered_january)
    end
  end

  context "with cards of the same product on different contracts" do
    let(:other_contract) { build_stubbed(:contract, organization:) }
    let(:other_contract_january) { card(api_calls_rate_card, Date.new(2027, 1, 1), contract: other_contract) }
    let(:contract_rate_cards) { [api_calls_january, other_contract_january] }

    it "selects a version for each contract" do
      expect(selected_cards).to contain_exactly(api_calls_january, other_contract_january)
    end
  end

  context "with two versions starting on the same day" do
    let(:earlier) { card(api_calls_rate_card, Date.new(2027, 1, 1), created_at: Time.zone.parse("2026-12-01")) }
    let(:later) { card(api_calls_rate_card, Date.new(2027, 1, 1), created_at: Time.zone.parse("2026-12-02")) }
    let(:contract_rate_cards) { [later, earlier] }

    it "selects the one created last" do
      expect(selected_cards).to eq([later])
    end

    context "when they were also created at the same time" do
      let(:earlier) { card(api_calls_rate_card, Date.new(2027, 1, 1), id: "00000000-0000-0000-0000-000000000001") }
      let(:later) { card(api_calls_rate_card, Date.new(2027, 1, 1), id: "00000000-0000-0000-0000-000000000002") }

      it "selects the one with the greater id" do
        expect(selected_cards).to eq([later])
      end
    end
  end

  context "with versions captured on different timezones" do
    let(:customer) { build_stubbed(:customer, organization:, timezone: "America/New_York") }
    let(:utc_version) { card(api_calls_rate_card, Date.new(2027, 1, 1), billing_timezone: "UTC") }
    # Jan 2 00:00 in Tokyo (UTC+9) is Jan 1 15:00 UTC.
    let(:tokyo_version) { card(api_calls_rate_card, Date.new(2027, 1, 2), billing_timezone: "Asia/Tokyo") }
    let(:contract_rate_cards) { [tokyo_version, utc_version] }
    let(:at) { Time.utc(2027, 1, 1, 18) } # After Tokyo midnight of Jan 2, before UTC midnight.

    it "selects the version whose own local day has started" do
      expect(selected_cards).to eq([tokyo_version])
    end

    context "when the instant is just before Tokyo midnight" do
      let(:at) { Time.utc(2027, 1, 1, 15) - 1.second }

      it "selects the earlier version" do
        expect(selected_cards).to eq([utc_version])
      end
    end

    context "when the instant is before every start" do
      let(:at) { Time.utc(2027, 1, 1) - 1.second } # Just before the UTC version starts.

      it "selects nothing" do
        expect(selected_cards).to eq([])
      end
    end

    context "when the local start dates are the same but the instants are not" do
      let(:utc_version) { card(api_calls_rate_card, Date.new(2027, 1, 2), billing_timezone: "UTC", created_at: tokyo_version.created_at - 1.day) }
      let(:at) { Time.utc(2027, 1, 2) }

      it "selects the later start even though that card was created first" do
        expect(selected_cards).to eq([utc_version])
      end
    end

    context "when the earlier version has no stored timezone" do
      let(:utc_version) { card(api_calls_rate_card, Date.new(2027, 1, 1)) }
      let(:contract_rate_cards) { [utc_version] }
      let(:at) { Time.utc(2027, 1, 1, 4, 59, 59) } # Dec 31 23:59:59 in New York.

      it "starts it at midnight in the customer's timezone" do
        expect(selected_cards).to eq([])
      end

      context "when the customer's day has started" do
        let(:at) { Time.utc(2027, 1, 1, 5) }

        it "selects it" do
          expect(selected_cards).to eq([utc_version])
        end
      end
    end
  end

  context "with a shuffled year of daily versions" do
    let(:comparisons) { Hash.new(0) }
    let(:ordered_versions) do
      tracked_instant = Struct.new(:value, :comparisons) do
        include Comparable

        def <=>(other)
          comparisons[:instants] += 1
          value <=> other.value
        end
      end
      version = Struct.new(:contract_id, :rate_card, :effective_date_in_billing_timezone, :created_at, :id)
      first_start = Time.utc(2027, 1, 1)
      Array.new(365) do |index|
        version.new(contract.id, api_calls_rate_card, tracked_instant.new(first_start + index.days, comparisons), first_start, index)
      end
    end
    let(:at) { ordered_versions[299].effective_date_in_billing_timezone }
    let(:contract_rate_cards) { ordered_versions.shuffle(random: Random.new(441)) }

    it "selects the exact boundary using at most two instant comparisons per version" do
      expect(selected_cards).to eq([ordered_versions[299]])
      expect(comparisons[:instants]).to be <= 2 * ordered_versions.size
    end
  end

  context "when the selected versions are not in input group order" do
    let(:contract_rate_cards) { [api_calls_february, seats_january, api_calls_january] }

    it "keeps the order in which the groups appear" do
      expect(selected_cards).to eq([api_calls_january, seats_january])
    end
  end

  context "without cards" do
    let(:contract_rate_cards) { [] }

    it "selects nothing" do
      expect(selected_cards).to eq([])
    end
  end
end
