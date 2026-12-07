# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::SpendingRules::FeeOrder do
  subject(:sorted) { described_class.sort(inputs) }

  let(:march_end) { Time.zone.parse("2026-04-01T00:00:00Z") }
  let(:april_end) { Time.zone.parse("2026-05-01T00:00:00Z") }
  let(:march_start) { Time.zone.parse("2026-03-01T00:00:00Z") }
  let(:april_start) { Time.zone.parse("2026-04-01T00:00:00Z") }

  let(:rows) do
    {
      "Support" => {amount: "80", window_ended_at: march_end, code: "support", from: march_start},
      "API calls EU" => {amount: "60", window_ended_at: march_end, code: "api_calls", from: march_start, grouped_by: {"region" => "eu"}},
      "API calls US" => {amount: "60", window_ended_at: march_end, code: "api_calls", from: march_start, grouped_by: {"region" => "us"}},
      "Storage" => {amount: "60", window_ended_at: march_end, code: "storage", from: march_start},
      "Exports old price" => {amount: "40", window_ended_at: march_end, code: "exports", from: march_start},
      "Exports new price" => {amount: "40", window_ended_at: march_end, code: "exports", from: Time.zone.parse("2026-03-16T00:00:00Z")},
      "Analytics" => {amount: "25", window_ended_at: march_end, code: "analytics", from: march_start},
      "Analytics true-up" => {amount: "25", window_ended_at: march_end, code: "analytics", from: march_start, parent: "Analytics"},
      "Platform" => {amount: "200", window_ended_at: april_end, code: "platform", from: april_start},
      "Seats" => {amount: "80", window_ended_at: april_end, code: "seats", from: april_start}
    }
  end
  let(:expected_order) do
    [
      "Support", "API calls EU", "API calls US", "Storage", "Exports old price", "Exports new price",
      "Analytics", "Analytics true-up", "Platform", "Seats"
    ]
  end
  let(:input_order) { rows.keys.reverse }
  let(:strategy) { :build }
  let(:parent_link) { :association }
  let(:saved_attributes) { {} }

  let(:fees) do
    rows.each_with_object({}) do |(label, row), fees|
      fees[label] = public_send(
        strategy,
        :fee,
        fee_type: :product,
        contract_rate_card: build_stubbed(:contract_rate_card, rate_card: build_stubbed(:rate_card, code: row[:code])),
        properties: {"from_datetime" => row[:from_text] || row[:from].utc.iso8601(6)},
        grouped_by: row.fetch(:grouped_by, {}),
        **parent_attributes(fees[row[:parent]]),
        **saved_attributes.fetch(label, {})
      )
    end
  end
  let(:ordered_fees) { fees }
  let(:labels) { ordered_fees.each_with_object({}.compare_by_identity) { |(label, fee), map| map[fee] = label } }
  let(:inputs) do
    input_order.map do |label|
      CatalogWallets::SpendingRules::FeeInput.new(
        fee: ordered_fees.fetch(label),
        window_started_at: rows[label][:window_ended_at] - 1.month,
        window_ended_at: rows[label][:window_ended_at],
        ranking_amount: BigDecimal(rows[label][:amount])
      )
    end
  end

  def parent_attributes(parent)
    if parent.nil?
      {}
    elsif parent_link == :association
      {true_up_parent_fee: parent}
    else
      {true_up_parent_fee_id: parent.id}
    end
  end

  def sorted_labels
    sorted.map { |input| labels.fetch(input.fee) }
  end

  it "orders by window end, then ranking amount, then code, segment start, groups and true-up" do
    expect(sorted_labels).to eq(expected_order)
  end

  it "returns the fee inputs it was given" do
    expect(sorted).to match_array(inputs)
  end

  it "writes nothing" do
    sorted

    expect(fees.values).to all(be_new_record)
  end

  context "with the fees given in another order" do
    let(:input_order) do
      ["Exports new price", "Seats", "Analytics true-up", "API calls US", "Support", "Platform", "Storage",
        "Analytics", "API calls EU", "Exports old price"]
    end

    it "gives the same order" do
      expect(sorted_labels).to eq(expected_order)
    end
  end

  context "with windows of different lengths ending together" do
    let(:rows) do
      {
        "One month" => {amount: "70", window_ended_at: march_end, code: "b_one_month", from: march_start},
        "Two months" => {amount: "50", window_ended_at: march_end, code: "a_two_months", from: Time.zone.parse("2026-02-01T00:00:00Z")}
      }
    end

    it "ranks them by amount in the same place" do
      expect(sorted_labels).to eq(["One month", "Two months"])
    end
  end

  context "with a card with pricing groups" do
    let(:rows) do
      {
        "API calls EU" => {amount: "70", window_ended_at: march_end, code: "api_calls", from: march_start, grouped_by: {"region" => "eu"}},
        "Support" => {amount: "65", window_ended_at: march_end, code: "support", from: march_start},
        "API calls US" => {amount: "60", window_ended_at: march_end, code: "api_calls", from: march_start, grouped_by: {"region" => "us"}}
      }
    end

    it "ranks each group fee on its own" do
      expect(sorted_labels).to eq(["API calls EU", "Support", "API calls US"])
    end
  end

  context "with groups inserted in different key orders" do
    let(:rows) do
      {
        "Region inserted first" => {amount: "10", window_ended_at: march_end, code: "api_calls", from: march_start, grouped_by: {"region" => "us", "plan" => "basic"}},
        "Plan inserted first" => {amount: "10", window_ended_at: march_end, code: "api_calls", from: march_start, grouped_by: {"plan" => "gold", "region" => "eu"}}
      }
    end

    it "compares the groups sorted by key" do
      expect(sorted_labels).to eq(["Region inserted first", "Plan inserted first"])
    end

    context "with the fees given in another order" do
      let(:input_order) { rows.keys }

      it "gives the same order" do
        expect(sorted_labels).to eq(["Region inserted first", "Plan inserted first"])
      end
    end
  end

  context "with a nil group value" do
    let(:rows) do
      {
        "EU" => {amount: "10", window_ended_at: march_end, code: "api_calls", from: march_start, grouped_by: {"region" => "eu"}},
        "Unknown region" => {amount: "10", window_ended_at: march_end, code: "api_calls", from: march_start, grouped_by: {"region" => nil}}
      }
    end

    it "orders the fees" do
      expect(sorted_labels).to eq(["EU", "Unknown region"])
    end
  end

  context "with nil groups" do
    let(:rows) do
      {
        "EU" => {amount: "10", window_ended_at: march_end, code: "api_calls", from: march_start, grouped_by: {"region" => "eu"}},
        "No groups" => {amount: "10", window_ended_at: march_end, code: "api_calls", from: march_start, grouped_by: nil}
      }
    end

    it "orders the fees as having no groups" do
      expect(sorted_labels).to eq(["EU", "No groups"])
    end
  end

  context "with segment starts written in different offsets" do
    let(:rows) do
      {
        "Earlier instant" => {amount: "10", window_ended_at: march_end, code: "exports", from_text: "2026-03-01T10:00:00+05:00"},
        "Later instant" => {amount: "10", window_ended_at: march_end, code: "exports", from_text: "2026-03-01T06:00:00Z"}
      }
    end

    it "compares them as instants" do
      expect(sorted_labels).to eq(["Earlier instant", "Later instant"])
    end
  end

  context "with a true-up given before its unsaved fee" do
    let(:rows) do
      {
        "Analytics" => {amount: "25", window_ended_at: march_end, code: "analytics", from: march_start},
        "Analytics true-up" => {amount: "25", window_ended_at: march_end, code: "analytics", from: march_start, parent: "Analytics"}
      }
    end

    it "places the true-up after its fee" do
      expect(sorted_labels).to eq(["Analytics", "Analytics true-up"])
    end

    context "with a saved true-up known only by its parent id" do
      let(:strategy) { :build_stubbed }
      let(:parent_link) { :id }

      it "places the true-up after its fee" do
        expect(sorted_labels).to eq(["Analytics", "Analytics true-up"])
      end
    end
  end

  context "with two pay-in-advance fees of one card in one window" do
    let(:rows) do
      {
        "First event" => {amount: "10", window_ended_at: march_end, code: "api_calls", from: march_start},
        "Second event" => {amount: "10", window_ended_at: march_end, code: "api_calls", from: march_start}
      }
    end
    let(:saved_attributes) do
      {
        "First event" => {pay_in_advance: true, pay_in_advance_event_transaction_id: "event_1"},
        "Second event" => {pay_in_advance: true, pay_in_advance_event_transaction_id: "event_2"}
      }
    end

    it "orders them by event transaction id" do
      expect(sorted_labels).to eq(["First event", "Second event"])
    end

    context "with the fees given in another order" do
      let(:input_order) { rows.keys }

      it "gives the same order" do
        expect(sorted_labels).to eq(["First event", "Second event"])
      end
    end
  end

  context "with a true-up larger than its fee" do
    let(:rows) do
      {
        "Analytics" => {amount: "25", window_ended_at: march_end, code: "analytics", from: march_start},
        "Analytics true-up" => {amount: "40", window_ended_at: march_end, code: "analytics", from: march_start, parent: "Analytics"},
        "Storage" => {amount: "30", window_ended_at: march_end, code: "storage", from: march_start}
      }
    end

    it "places the true-up by its own amount" do
      expect(sorted_labels).to eq(["Analytics true-up", "Storage", "Analytics"])
    end
  end

  context "with saved fees whose ids and creation times run the other way" do
    let(:strategy) { :build_stubbed }
    let(:saved_attributes) do
      expected_order.each_with_index.to_h do |label, index|
        [label, {id: format("00000000-0000-0000-0000-%012d", 100 - index), created_at: april_end - index.hours}]
      end
    end

    it "ignores ids and creation times" do
      expect(sorted_labels).to eq(expected_order)
    end

    context "with the fees rebuilt without ids" do
      let(:ordered_fees) do
        fees.each_with_object({}) do |(label, fee), copies|
          parent = copies[rows[label][:parent]]
          copies[label] = fee.dup.tap do |copy|
            copy.assign_attributes(contract_rate_card: fee.contract_rate_card, created_at: april_end + copies.size.hours)
            copy.true_up_parent_fee = parent if parent
          end
        end
      end

      it "gives the same order" do
        expect(sorted_labels).to eq(expected_order)
      end

      it "keeps the copies unsaved" do
        sorted

        expect(ordered_fees.values).to all(be_new_record)
      end
    end
  end
end
