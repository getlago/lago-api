# frozen_string_literal: true

require "rails_helper"

RSpec.describe Fees::PaidCreditService do
  subject(:paid_credit_service) do
    described_class.new(invoice:, customer:, wallet_transaction:)
  end

  let(:customer) { create(:customer) }
  let(:organization) { customer.organization }
  let(:billing_entity) { customer.billing_entity }
  let(:invoice) { create(:invoice, organization:) }
  let(:subscription) { create(:subscription, customer:) }
  let(:wallet) { create(:wallet, customer:, rate_amount: "1.00") }
  let(:wallet_transaction) do
    create(:wallet_transaction, wallet:, amount: "15.00", credit_amount: "15.00")
  end

  before { subscription }

  describe ".create" do
    it "creates a fee" do
      result = paid_credit_service.create

      expect(result).to be_success
      expect(result.fee).to have_attributes(
        id: String,
        fee_type: "credit",
        organization_id: organization.id,
        billing_entity_id: billing_entity.id,
        invoice_id: invoice.id,
        invoiceable_type: "WalletTransaction",
        invoiceable_id: wallet_transaction.id,
        amount_cents: 1500,
        precise_amount_cents: 1500.0,
        amount_currency: "EUR",
        taxes_amount_cents: 0,
        taxes_precise_amount_cents: 0.0,
        taxes_rate: 0,
        unit_amount_cents: 100,
        units: 15,
        payment_status: "pending",
        precise_unit_amount: 1
      )
    end

    context "when the wallet rate does not convert exactly to a Float" do
      let(:wallet) { create(:wallet, customer:, rate_amount: "90.32") }
      let(:wallet_transaction) do
        create(:wallet_transaction, wallet:, amount: "90.32", credit_amount: "1.00")
      end

      it "stores the exact precise unit amount" do
        result = paid_credit_service.create

        expect(result).to be_success
        expect(result.fee.reload).to have_attributes(
          unit_amount_cents: 9032,
          precise_unit_amount: BigDecimal("90.32") # 9032 cents / 100
        )
      end
    end

    [["JPY", "9032", BigDecimal("9032")], ["KWD", "9.032", BigDecimal("9.032")]].each do |currency, rate_amount, expected|
      context "when the wallet currency is #{currency}" do
        let(:wallet) { create(:wallet, customer:, currency:, rate_amount:) }
        let(:wallet_transaction) do
          create(:wallet_transaction, wallet:, amount: rate_amount, credit_amount: "1.00")
        end

        it "divides by the currency subunit" do
          result = paid_credit_service.create

          expect(result).to be_success
          expect(result.fee.reload).to have_attributes(
            amount_currency: currency,
            unit_amount_cents: 9032,
            precise_unit_amount: expected # 9032 / 1 for JPY, 9032 / 1000 for KWD
          )
        end
      end
    end

    context "when fee already exists on the period" do
      before do
        create(
          :fee,
          invoiceable_type: "WalletTransaction",
          invoiceable_id: wallet_transaction.id,
          invoice:
        )
      end

      it "does not create a new fee" do
        expect { paid_credit_service.create }.not_to change(Fee, :count)
      end
    end
  end
end
