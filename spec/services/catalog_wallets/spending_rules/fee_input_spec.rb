# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::SpendingRules::FeeInput do
  describe ".from_invoiced_fee" do
    subject(:fee_input) { described_class.from_invoiced_fee(fee) }

    let(:fee) { build(:product_fee, pay_in_advance_event_transaction_id:, properties: {"from_datetime" => "2027-03-01T00:00:00.000000Z"}) }
    let(:pay_in_advance_event_transaction_id) { nil }

    it "gives a periodic fee no window start" do
      expect(fee_input).to have_attributes(fee:, window_started_at: nil)
    end

    context "with a fee priced from an event" do
      let(:pay_in_advance_event_transaction_id) { "event_1" }

      it "gives the fee its own window start" do
        expect(fee_input).to have_attributes(fee:, window_started_at: Time.zone.parse("2027-03-01"))
      end
    end
  end
end
