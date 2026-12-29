# frozen_string_literal: true

require "rails_helper"

RSpec.describe FeeDisplayHelper do
  subject(:helper) { described_class }

  describe ".fee_title" do
    subject { helper.fee_title(fee) }

    let(:charge) { create(:standard_charge, invoice_display_name: "Compute") }

    context "when grouped_by is empty and there is no charge filter" do
      let(:fee) { create(:fee, charge:, fee_type: "charge", grouped_by: {}, invoice_display_name: nil, total_aggregated_units: 0) }

      it "returns invoice_name" do
        expect(subject).to eq("Compute")
      end
    end

    context "when grouped_by is present and there is no charge filter" do
      let(:fee) { create(:fee, charge:, fee_type: "charge", grouped_by: {"region" => "eu"}, invoice_display_name: nil, total_aggregated_units: 0) }

      it "returns invoice_name appended with the grouped_by values" do
        expect(subject).to eq("Compute • eu")
      end
    end

    context "when charge filter is present and grouped_by is empty" do
      let(:charge_filter) { create(:charge_filter, charge:, invoice_display_name: "EU Premium") }
      let(:fee) { create(:fee, charge:, fee_type: "charge", grouped_by: {}, charge_filter:, invoice_display_name: nil, total_aggregated_units: 0) }

      it "returns invoice_name appended with the filter display name" do
        expect(subject).to eq("Compute • EU Premium")
      end
    end

    context "when charge filter is present and grouped_by is present" do
      let(:charge_filter) { create(:charge_filter, charge:, invoice_display_name: "EU Premium") }
      let(:fee) { create(:fee, charge:, fee_type: "charge", grouped_by: {"region" => "eu"}, charge_filter:, invoice_display_name: nil, total_aggregated_units: 0) }

      it "returns invoice_name appended with grouped_by values and filter display name" do
        expect(subject).to eq("Compute • eu • EU Premium")
      end
    end

    context "when product filter is present" do
      let(:product) { create(:product, organization: charge.organization, name: "Compute") }
      let(:product_filter) { create(:product_filter, product:, invoice_display_name: "EU Premium") }
      let(:fee) do
        build(
          :fee,
          charge: nil,
          fee_type: "product",
          invoiceable: product,
          subscription: nil,
          product_filter:,
          grouped_by: {},
          invoice_display_name: nil
        )
      end

      it "returns invoice_name appended with the product filter display name" do
        expect(subject).to eq("Compute • EU Premium")
      end
    end

    context "when it is a credit purchase fee" do
      let(:fee) { build(:credit_purchase_fee, invoice_display_name: nil) }

      it "returns the fee type" do
        expect(subject).to eq("credit_purchase")
      end
    end
  end

  describe ".should_display_subscription_fee?" do
    subject { helper.should_display_subscription_fee?(invoice_subscription) }

    let(:invoice) { create(:invoice) }
    let(:subscription) { create(:subscription) }

    let(:invoice_subscription) do
      create(:invoice_subscription, invoice:, subscription:)
    end

    context "when invoice_subscription is blank" do
      let(:invoice_subscription) { nil }

      it { is_expected.to be false }
    end

    context "when the invoice is progressive billing" do
      before { allow(invoice).to receive(:progressive_billing?).and_return(true) }

      it { is_expected.to be false }
    end

    context "when there is no charge fee and no fixed charge fee" do
      before do
        create(:fee, subscription_id: subscription.id, invoice_id: invoice.id, amount_cents: 0)
      end

      it "displays the subscription fee even when it is zero" do
        expect(subject).to be true
      end
    end

    context "when there is a positive usage charge fee and a zero subscription fee" do
      before do
        create(:charge_fee, subscription_id: subscription.id, invoice_id: invoice.id, amount_cents: 500)
        create(:fee, subscription_id: subscription.id, invoice_id: invoice.id, amount_cents: 0)
      end

      it "hides the zero subscription fee" do
        expect(subject).to be false
      end
    end

    context "when there is a positive fixed charge fee and a zero subscription fee" do
      before do
        create(:fixed_charge_fee, subscription_id: subscription.id, invoice_id: invoice.id, amount_cents: 500)
        create(:fee, subscription_id: subscription.id, invoice_id: invoice.id, amount_cents: 0)
      end

      it "hides the zero subscription fee" do
        expect(subject).to be false
      end
    end

    context "when there is a positive fixed charge fee and a positive subscription fee" do
      before do
        create(:fixed_charge_fee, subscription_id: subscription.id, invoice_id: invoice.id, amount_cents: 500)
        create(:fee, subscription_id: subscription.id, invoice_id: invoice.id, amount_cents: 300)
      end

      it "displays the subscription fee" do
        expect(subject).to be true
      end
    end
  end

  describe ".grouped_by_display" do
    let(:charge) { create(:standard_charge, properties:) }
    let(:fee) { create(:fee, charge:, fee_type: "charge", grouped_by:, total_aggregated_units: 10) }
    let(:grouped_by) do
      {
        "key_1" => "mercredi",
        "key_2" => "week_01",
        "key_3" => "2024"
      }
    end
    let(:properties) do
      {
        "amount" => "5",
        "grouped_by" => %w[key_1 key_2 key_3]
      }
    end

    context "when a standard charge fee has grouped_by property" do
      it "formats the grouped_by values with bullet points" do
        expect(helper.grouped_by_display(fee)).to eq(" • mercredi • week_01 • 2024")
      end
    end

    context "when the charge properties are missing the grouped_by property" do
      let(:properties) do
        {
          "amount" => "5"
        }
      end

      it "returns valid response" do
        expect(helper.grouped_by_display(fee)).to eq(" • mercredi • week_01 • 2024")
      end
    end

    context "when some grouped_by values are nil" do
      let(:grouped_by) do
        {
          "key_1" => nil,
          "key_2" => "week_01",
          "key_3" => "2024"
        }
      end

      it "skips nil values and formats only the present values" do
        expect(helper.grouped_by_display(fee)).to eq(" • week_01 • 2024")
      end
    end
  end

  describe ".format_with_precision" do
    subject { helper.format_with_precision(fee, amount) }

    let(:fee) { create(:fee, amount_currency: "USD") }
    let(:amount) { "0.12345678" }

    context "when fee does not have pricing unit usage" do
      it "returns the rounded amount with currency symbol" do
        expect(subject).to eq "$0.123457"
      end
    end

    context "when fee has pricing unit usage" do
      let!(:pricing_unit_usage) { create(:pricing_unit_usage, fee:) }

      it "returns the rounded amount with the pricing unit's short name" do
        expect(subject).to eq "0.123457 #{pricing_unit_usage.short_name}"
      end
    end
  end

  describe ".format_as_currency" do
    subject { helper.format_as_currency(fee, amount) }

    let(:fee) { create(:fee, amount_currency: "USD") }
    let(:amount) { "10.53" }

    context "when fee does not have pricing unit usage" do
      it "returns the amount with the appropriate currency symbol" do
        expect(subject).to eq "$10.53"
      end
    end

    context "when fee has pricing unit usage" do
      let!(:pricing_unit_usage) { create(:pricing_unit_usage, fee:) }

      it "returns the amount with the pricing unit's short name" do
        expect(subject).to eq "10.53 #{pricing_unit_usage.short_name}"
      end
    end
  end

  describe ".format_percentage_rate" do
    it "rounds float artifacts and removes trailing zeros" do
      expect(helper.format_percentage_rate("0.8999999999999999")).to eq("0.9%")
      expect(helper.format_percentage_rate("0.7000000000000001")).to eq("0.7%")
      expect(helper.format_percentage_rate("5.55")).to eq("5.55%")
      expect(helper.format_percentage_rate("5")).to eq("5%")
      expect(helper.format_percentage_rate("100")).to eq("100%")
      expect(helper.format_percentage_rate("0.001")).to eq("0.001%")
      expect(helper.format_percentage_rate("2.125")).to eq("2.125%")
      expect(helper.format_percentage_rate("1.0")).to eq("1%")
      expect(helper.format_percentage_rate("0.0000004")).to eq("0.0000004%")
    end

    it "returns nil when the rate is blank" do
      expect(helper.format_percentage_rate("")).to be_nil
    end
  end

  describe ".format_amount" do
    subject { helper.format_amount(fee) }

    let(:fee) { create(:fee, amount_cents: 1000, amount_currency: "USD") }

    context "when fee does not have pricing unit usage" do
      it "returns fee amount with the appropriate currency symbol" do
        expect(subject).to eq "$10.00"
      end
    end

    context "when fee has pricing unit usage" do
      let!(:pricing_unit_usage) { create(:pricing_unit_usage, fee:, amount_cents: 505) }

      it "returns fee's pricing unit usage amount and with the unit's short name" do
        expect(subject).to eq "5.05 #{pricing_unit_usage.short_name}"
      end
    end
  end
end
