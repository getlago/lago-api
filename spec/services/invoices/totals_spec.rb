# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::Totals do
  let(:invoice) do
    build_stubbed(
      :invoice,
      fees_amount_cents: 530,
      progressive_billing_credit_amount_cents: 30,
      coupons_amount_cents: 100,
      prepaid_credit_before_tax_amount_cents: 7,
      sub_total_excluding_taxes_amount_cents: 1_000,
      taxes_amount_cents: 200,
      sub_total_including_taxes_amount_cents: 5_000,
      credit_notes_amount_cents: 11
    )
  end

  describe ".sub_total_excluding_taxes_amount_cents" do
    subject(:sub_total) { described_class.sub_total_excluding_taxes_amount_cents(invoice) }

    it "subtracts the credits applied before tax from the fees" do
      expect(sub_total).to eq(393) # 530 - 30 - 100 - 7
      expect(invoice).not_to be_changed
    end
  end

  describe ".sub_total_including_taxes_amount_cents" do
    subject(:sub_total) { described_class.sub_total_including_taxes_amount_cents(invoice) }

    it "adds the taxes to the sub total set on the invoice" do
      expect(sub_total).to eq(1_200) # 1_000 + 200
      expect(invoice).not_to be_changed
    end
  end

  describe ".total_amount_cents" do
    subject(:total) { described_class.total_amount_cents(invoice) }

    it "subtracts the credit notes from the sub total including taxes set on the invoice" do
      expect(total).to eq(4_989) # 5_000 - 11
      expect(invoice).not_to be_changed
    end
  end
end
