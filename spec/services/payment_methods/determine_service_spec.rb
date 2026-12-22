# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentMethods::DetermineService do
  subject(:service) { described_class.new(invoice:, customer:, payment_method_params:) }

  let_it_be(:organization) { create_default(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:default_payment_method) { create(:payment_method, customer:, is_default: true) }
  let(:payment_method_params) { {} }

  before { default_payment_method }

  describe "#call" do
    context "when payment_method_params are present" do
      context "when payment_method_type is manual" do
        let(:invoice) { create(:invoice, customer:, organization:) }
        let(:payment_method_params) { {payment_method_type: "manual"} }

        it "returns nil" do
          result = service.call

          expect(result).to be_success
          expect(result.payment_method).to be_nil
        end
      end

      context "when payment_method_id is provided" do
        let(:invoice) { create(:invoice, customer:, organization:) }
        let(:override_payment_method) { create(:payment_method, customer:, is_default: false) }
        let(:payment_method_params) { {payment_method_id: override_payment_method.id} }

        it "returns the specified payment method" do
          result = service.call

          expect(result).to be_success
          expect(result.payment_method).to eq(override_payment_method)
        end

        context "when the payment_method_id does not exist" do
          let(:payment_method_params) { {payment_method_id: "00000000-0000-0000-0000-000000000000"} }

          it "returns nil" do
            result = service.call

            expect(result).to be_success
            expect(result.payment_method).to be_nil
          end
        end
      end

      context "when no payment_method_id is provided" do
        let(:invoice) { create(:invoice, customer:, organization:) }
        let(:payment_method_params) { {payment_method_type: "provider"} }

        it "returns the customer default payment method" do
          result = service.call

          expect(result).to be_success
          expect(result.payment_method).to eq(default_payment_method)
        end
      end
    end

    context "when payment_method_params are absent" do
      context "with a subscription invoice" do
        let(:plan) { create(:plan, organization:) }
        let(:invoice) { create(:invoice, customer:, organization:, invoice_type: :subscription) }

        context "when subscription has no payment method configured" do
          let(:subscription) { create(:subscription, customer:, plan:, organization:) }

          before { create(:invoice_subscription, invoice:, subscription:) }

          it "returns the customer default payment method" do
            result = service.call

            expect(result).to be_success
            expect(result.payment_method).to eq(default_payment_method)
          end
        end

        context "when subscription has a payment method" do
          let(:subscription_payment_method) { create(:payment_method, customer:, is_default: false) }
          let(:subscription) { create(:subscription, customer:, plan:, organization:, payment_method: subscription_payment_method) }

          before { create(:invoice_subscription, invoice:, subscription:) }

          it "returns the subscription payment method" do
            result = service.call

            expect(result).to be_success
            expect(result.payment_method).to eq(subscription_payment_method)
          end
        end

        context "when subscription has manual payment method type" do
          let(:subscription) { create(:subscription, customer:, plan:, organization:, payment_method_type: "manual") }

          before { create(:invoice_subscription, invoice:, subscription:) }

          it "returns nil" do
            result = service.call

            expect(result).to be_success
            expect(result.payment_method).to be_nil
          end
        end

        context "when invoice has no invoice subscriptions" do
          it "returns nil" do
            result = service.call

            expect(result).to be_success
            expect(result.payment_method).to be_nil
          end
        end
      end

      context "with an advance_charges invoice" do
        let(:plan) { create(:plan, organization:) }
        let(:invoice) { create(:invoice, customer:, organization:, invoice_type: :advance_charges) }
        let(:subscription) { create(:subscription, customer:, plan:, organization:) }

        before { create(:invoice_subscription, invoice:, subscription:) }

        it "returns the customer default payment method" do
          result = service.call

          expect(result).to be_success
          expect(result.payment_method).to eq(default_payment_method)
        end
      end

      context "with a progressive_billing invoice" do
        let(:plan) { create(:plan, organization:) }
        let(:invoice) { create(:invoice, customer:, organization:, invoice_type: :progressive_billing) }
        let(:subscription) { create(:subscription, customer:, plan:, organization:) }

        before { create(:invoice_subscription, invoice:, subscription:) }

        it "returns the customer default payment method" do
          result = service.call

          expect(result).to be_success
          expect(result.payment_method).to eq(default_payment_method)
        end
      end

      context "with a credit invoice" do
        let(:wallet) { create(:wallet, customer:, organization:) }
        let(:invoice) { create(:invoice, :credit, customer:, organization:) }

        context "when invoice has no wallet transaction" do
          it "returns nil" do
            result = service.call

            expect(result).to be_success
            expect(result.payment_method).to be_nil
          end
        end

        context "when wallet transaction has manual payment method type" do
          before { create(:wallet_transaction, wallet:, invoice:, source: :manual, payment_method_type: "manual") }

          it "returns nil" do
            result = service.call

            expect(result).to be_success
            expect(result.payment_method).to be_nil
          end
        end

        context "when wallet transaction has a payment method" do
          let(:wt_payment_method) { create(:payment_method, customer:, is_default: false) }

          before { create(:wallet_transaction, wallet:, invoice:, source: :manual, payment_method: wt_payment_method) }

          it "returns the wallet transaction payment method" do
            result = service.call

            expect(result).to be_success
            expect(result.payment_method).to eq(wt_payment_method)
          end
        end

        context "when wallet transaction source is interval" do
          before { create(:wallet_transaction, wallet:, invoice:, source: :interval) }

          context "when recurring rule has manual payment method type" do
            before { create(:recurring_transaction_rule, wallet:, payment_method_type: "manual") }

            it "returns nil" do
              result = service.call

              expect(result).to be_success
              expect(result.payment_method).to be_nil
            end
          end

          context "when recurring rule has a payment method" do
            let(:rule_payment_method) { create(:payment_method, customer:, is_default: false) }

            before { create(:recurring_transaction_rule, wallet:, payment_method: rule_payment_method) }

            it "returns the recurring rule payment method" do
              result = service.call

              expect(result).to be_success
              expect(result.payment_method).to eq(rule_payment_method)
            end
          end

          context "when there is no active recurring rule" do
            it "falls through to the wallet configuration" do
              result = service.call

              expect(result).to be_success
              expect(result.payment_method).to eq(default_payment_method)
            end
          end
        end

        context "when wallet transaction source is threshold" do
          let(:rule_payment_method) { create(:payment_method, customer:, is_default: false) }

          before do
            create(:wallet_transaction, wallet:, invoice:, source: :threshold)
            create(:recurring_transaction_rule, wallet:, payment_method: rule_payment_method)
          end

          it "returns the recurring rule payment method" do
            result = service.call

            expect(result).to be_success
            expect(result.payment_method).to eq(rule_payment_method)
          end
        end

        context "when wallet has manual payment method type" do
          let(:wallet) { create(:wallet, customer:, organization:, payment_method_type: "manual") }

          before { create(:wallet_transaction, wallet:, invoice:, source: :manual) }

          it "returns nil" do
            result = service.call

            expect(result).to be_success
            expect(result.payment_method).to be_nil
          end
        end

        context "when wallet has a payment method" do
          let(:wallet_payment_method) { create(:payment_method, customer:, is_default: false) }
          let(:wallet) { create(:wallet, customer:, organization:, payment_method: wallet_payment_method) }

          before { create(:wallet_transaction, wallet:, invoice:, source: :manual) }

          it "returns the wallet payment method" do
            result = service.call

            expect(result).to be_success
            expect(result.payment_method).to eq(wallet_payment_method)
          end
        end

        context "when no payment method is configured on wallet-related objects" do
          before { create(:wallet_transaction, wallet:, invoice:, source: :manual) }

          it "returns the customer default payment method" do
            result = service.call

            expect(result).to be_success
            expect(result.payment_method).to eq(default_payment_method)
          end
        end
      end

      context "with a contract invoice" do
        let(:invoice) { create(:invoice, customer:, organization:, invoice_type: :contract) }
        let(:contract) { create(:contract, organization:, customer:) }
        let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:) }
        let(:rate_card_rate) { create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card) }

        before do
          create(
            :fee,
            invoice:,
            organization:,
            subscription: nil,
            fee_type: :product,
            invoiceable: contract_rate_card.rate_card.product,
            contract:,
            contract_rate_card:,
            rate_card_rate:
          )
        end

        context "when contract has no payment method configured" do
          it "returns the customer default payment method" do
            result = service.call

            expect(result).to be_success
            expect(result.payment_method).to eq(default_payment_method)
          end
        end

        context "when contract has a payment method" do
          let(:contract_payment_method) { create(:payment_method, customer:, is_default: false) }
          let(:contract) { create(:contract, organization:, customer:, payment_method: contract_payment_method) }

          it "returns the contract payment method" do
            result = service.call

            expect(result).to be_success
            expect(result.payment_method).to eq(contract_payment_method)
          end
        end

        context "when contract has manual payment method type" do
          let(:contract) { create(:contract, organization:, customer:, payment_method_type: "manual") }

          it "returns nil" do
            result = service.call

            expect(result).to be_success
            expect(result.payment_method).to be_nil
          end
        end

        context "when fees belong to several contracts" do
          let(:contract_payment_method) { create(:payment_method, customer:, is_default: false) }
          let(:contract) { create(:contract, organization:, customer:, payment_method: contract_payment_method, created_at: 2.days.ago) }
          let(:later_payment_method) { create(:payment_method, customer:, is_default: false) }
          let(:later_contract) do
            create(:contract, organization:, customer:, payment_method: later_payment_method, created_at: contract.created_at + 1.day)
          end
          let(:later_contract_rate_card) { create(:contract_rate_card, organization:, contract: later_contract) }
          let(:later_rate_card_rate) { create(:rate_card_rate, organization:, rate_card: later_contract_rate_card.rate_card) }

          before do
            create(
              :fee,
              invoice:,
              organization:,
              subscription: nil,
              fee_type: :product,
              invoiceable: later_contract_rate_card.rate_card.product,
              contract: later_contract,
              contract_rate_card: later_contract_rate_card,
              rate_card_rate: later_rate_card_rate
            )
          end

          it "returns the payment method of the earliest contract" do
            result = service.call

            expect(result.payment_method).to eq(contract_payment_method)
          end
        end
      end

      context "with an advance_charges invoice holding a fee of another customer's contract" do
        let(:invoice) { create(:invoice, customer:, organization:, invoice_type: :advance_charges) }
        let(:contract) { create(:contract, organization:, customer: create(:customer, organization:)) }
        let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:) }

        before do
          create(
            :fee,
            invoice:,
            organization:,
            subscription: nil,
            fee_type: :product,
            invoiceable: contract_rate_card.rate_card.product,
            contract:,
            contract_rate_card:,
            rate_card_rate: create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card)
          )
        end

        it "does not use that contract to pick the payment method" do
          result = service.call

          expect(result.payment_method).to be_nil
        end
      end

      context "with an advance_charges invoice holding a contract fee without billing segment" do
        let(:invoice) { create(:invoice, customer:, organization:, invoice_type: :advance_charges) }
        let(:contract_payment_method) { create(:payment_method, customer:, is_default: false) }
        let(:contract) { create(:contract, organization:, customer:, payment_method: contract_payment_method) }
        let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:) }

        before do
          create(
            :fee,
            invoice:,
            organization:,
            subscription: nil,
            fee_type: :product,
            invoiceable: contract_rate_card.rate_card.product,
            contract:,
            contract_rate_card:,
            rate_card_rate: create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card)
          )
        end

        it "returns the payment method of the fee contract" do
          result = service.call

          expect(result).to be_success
          expect(result.payment_method).to eq(contract_payment_method)
        end

        context "when fees belong to several contracts" do
          let(:later_payment_method) { create(:payment_method, customer:, is_default: false) }
          let(:later_contract) do
            create(:contract, organization:, customer:, payment_method: later_payment_method, created_at: contract.created_at + 1.day)
          end
          let(:later_contract_rate_card) { create(:contract_rate_card, organization:, contract: later_contract) }

          before do
            create(
              :fee,
              invoice:,
              organization:,
              subscription: nil,
              fee_type: :product,
              invoiceable: later_contract_rate_card.rate_card.product,
              contract: later_contract,
              contract_rate_card: later_contract_rate_card,
              rate_card_rate: create(:rate_card_rate, organization:, rate_card: later_contract_rate_card.rate_card)
            )
          end

          it "returns the payment method of the earliest contract" do
            result = service.call

            expect(result.payment_method).to eq(contract_payment_method)
          end
        end
      end

      context "with a credit purchase invoice" do
        let(:invoice) { create(:invoice, :credit_purchase, customer:, organization:) }
        let(:contract) { create(:contract, organization:, customer:) }
        let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
        let(:wallet_transaction) do
          create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, purchase_amount_cents: 8_000)
        end

        before { create(:credit_purchase_fee, invoice:, organization:, wallet_transaction:) }

        it "returns the customer default payment method" do
          result = service.call

          expect(result).to be_success
          expect(result.payment_method).to eq(default_payment_method)
        end

        context "when the invoice also has a fee of the wallet's contract" do
          let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:) }

          before do
            create(
              :fee,
              invoice:,
              organization:,
              subscription: nil,
              fee_type: :product,
              invoiceable: contract_rate_card.rate_card.product,
              contract:,
              contract_rate_card:,
              rate_card_rate: create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card)
            )
          end

          context "when the contract has a payment method" do
            let(:contract_payment_method) { create(:payment_method, customer:, is_default: false) }
            let(:contract) { create(:contract, organization:, customer:, payment_method: contract_payment_method) }

            it "returns the customer default payment method" do
              result = service.call

              expect(result).to be_success
              expect(result.payment_method).to eq(default_payment_method)
            end
          end

          context "when the contract has manual payment method type" do
            let(:contract) { create(:contract, organization:, customer:, payment_method_type: "manual") }

            it "returns the customer default payment method" do
              result = service.call

              expect(result).to be_success
              expect(result.payment_method).to eq(default_payment_method)
            end
          end
        end

        context "when the customer has no default payment method" do
          let(:default_payment_method) { nil }

          it "returns nil" do
            result = service.call

            expect(result).to be_success
            expect(result.payment_method).to be_nil
          end
        end
      end

      context "with a one_off invoice" do
        let(:invoice) { create(:invoice, customer:, organization:, invoice_type: :one_off) }

        it "returns the customer default payment method" do
          result = service.call

          expect(result).to be_success
          expect(result.payment_method).to eq(default_payment_method)
        end
      end
    end

    context "with multi_connection" do
      let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
      let(:customer) { create(:customer, organization:) }
      let(:invoice) { create(:invoice, customer:, organization:, invoice_type: :one_off) }
      let(:stripe_customer) { create(:stripe_customer, customer:) }
      let(:gocardless_customer) { create(:gocardless_customer, customer:) }
      let(:snapshot_connection) { stripe_customer }
      let(:default_payment_method) do
        create(:payment_method, customer:, payment_provider_customer: stripe_customer, is_default: true)
      end

      before { create(:invoice_connection, invoice:, category: :payment, payment_provider_customer: snapshot_connection) }

      it "returns the default payment method of the snapshotted connection" do
        result = service.call

        expect(result).to be_success
        expect(result.payment_method).to eq(default_payment_method)
      end

      context "when the default payment method is on another connection" do
        let(:snapshot_connection) { gocardless_customer }

        before { create(:payment_method, customer:, payment_provider_customer: gocardless_customer, is_default: false) }

        it "returns nil" do
          result = service.call

          expect(result).to be_success
          expect(result.payment_method).to be_nil
        end

        context "when multi_connection is disabled" do
          let(:organization) { create(:organization) }

          it "returns the customer default payment method" do
            expect(service.call.payment_method).to eq(default_payment_method)
          end
        end
      end

      context "when the invoice skipped the payment connection" do
        let(:snapshot_connection) { nil }

        it "returns nil" do
          expect(service.call.payment_method).to be_nil
        end
      end

      context "when payment_method_params name a payment method" do
        let(:payment_method_params) { {payment_method_id: override_payment_method.id} }

        context "when it is on the snapshotted connection" do
          let(:override_payment_method) do
            create(:payment_method, customer:, payment_provider_customer: stripe_customer, provider_method_id: "pm_other", is_default: false)
          end

          it "returns it" do
            expect(service.call.payment_method).to eq(override_payment_method)
          end
        end

        context "when it is on another connection" do
          let(:override_payment_method) do
            create(:payment_method, customer:, payment_provider_customer: gocardless_customer, is_default: false)
          end

          it "returns nil" do
            expect(service.call.payment_method).to be_nil
          end
        end
      end

      context "with a subscription invoice whose subscription has a payment method on another connection" do
        let(:invoice) { create(:invoice, customer:, organization:, invoice_type: :subscription) }
        let(:subscription_payment_method) do
          create(:payment_method, customer:, payment_provider_customer: gocardless_customer, is_default: false)
        end
        let(:subscription) do
          create(:subscription, customer:, organization:, plan: create(:plan, organization:), payment_method: subscription_payment_method)
        end

        before { create(:invoice_subscription, invoice:, subscription:) }

        it "returns nil" do
          expect(service.call.payment_method).to be_nil
        end
      end
    end
  end
end
