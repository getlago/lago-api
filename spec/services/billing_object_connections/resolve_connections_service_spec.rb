# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingObjectConnections::ResolveConnectionsService do
  subject(:result) { described_class.call(customer:, params:, cache:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let(:cache) { false }
  let(:default) do
    {
      "payment" => {behavior: "inherit", code: nil, connection: nil},
      "tax" => {behavior: "inherit", code: nil, connection: nil},
      "accounting" => {behavior: "inherit", code: nil, connection: nil},
      "crm" => {behavior: "inherit", code: nil, connection: nil}
    }
  end

  let_it_be(:stripe_connection) { create(:stripe_customer, customer:, code: "stripe_us") }
  let_it_be(:netsuite_connection) { create(:netsuite_customer, customer:, code: "netsuite_main") }

  describe "#call" do
    context "when params are blank" do
      let(:params) { {} }

      it "returns no connections" do
        expect(result).to be_success
        expect(result.connections).to eq({})
      end
    end

    context "when the customer is nil" do
      let(:customer) { nil }
      let(:params) { {connections: {payment: {code: "stripe_us"}}} }

      it "returns no connections" do
        expect(result).to be_success
        expect(result.connections).to eq({})
      end
    end

    context "when the connections key is absent" do
      let(:params) { {name: "whatever"} }

      it "resolves no category" do
        expect(result).to be_success
        expect(result.connections).to eq({})
      end
    end

    [false, true].each do |cache_value|
      context "with cache: #{cache_value}" do
        let(:cache) { cache_value }

        context "with a payment code" do
          let(:params) { {connections: {payment: {code: "stripe_us"}}} }

          before { stripe_connection }

          it "resolves the payment provider customer" do
            expect(result).to be_success
            expect(result.connections).to eq(default.merge(
              "payment" => {behavior: "specific", code: "stripe_us", connection: stripe_connection}
            ))
          end
        end

        context "with an integration code" do
          let(:params) { {connections: {accounting: {code: "netsuite_main"}}} }

          before { netsuite_connection }

          it "resolves the integration customer" do
            expect(result.connections).to eq(default.merge(
              "accounting" => {behavior: "specific", code: "netsuite_main", connection: netsuite_connection}
            ))
          end
        end

        context "with string keys" do
          let(:params) { {"connections" => {"payment" => {"code" => "stripe_us"}}}.with_indifferent_access }

          before { stripe_connection }

          it "resolves the connection" do
            expect(result.connections).to eq(default.merge(
              "payment" => {behavior: "specific", code: "stripe_us", connection: stripe_connection}
            ))
          end
        end

        context "with skip" do
          let(:params) { {connections: {tax: {behavior: "skip"}}} }

          it "resolves no connection for that category" do
            expect(result).to be_success
            expect(result.connections).to eq(default.merge(
              "tax" => {behavior: "skip", code: nil, connection: nil}
            ))
          end
        end

        context "with inherit" do
          let(:params) { {connections: {payment: {behavior: "inherit"}}} }

          before { stripe_connection }

          it "does not resolve the customer default" do
            expect(result).to be_success
            expect(result.connections).to eq(default)
          end
        end

        context "when the code does not exist" do
          let(:params) { {connections: {payment: {code: "does_not_exist"}}} }

          before { stripe_connection }

          it "resolves no connection" do
            expect(result).not_to be_success
            expect(result.error.messages[:connections]).to include("connection_not_found")
          end
        end

        context "when the code belongs to another customer" do
          let(:other_customer) { create(:customer, organization:) }
          let(:params) { {connections: {payment: {code: "stripe_other"}}} }

          before { create(:stripe_customer, customer: other_customer, code: "stripe_other") }

          it "resolves no connection" do
            expect(result).not_to be_success
            expect(result.error.messages[:connections]).to include("connection_not_found")
          end
        end

        context "when the code exists in another category" do
          let(:params) { {connections: {crm: {code: "netsuite_main"}}} }

          before { netsuite_connection }

          it "resolves no connection" do
            expect(result).not_to be_success
            expect(result.error.messages[:connections]).to include("connection_not_found")
          end
        end

        context "with every category at once" do
          let(:params) do
            {
              connections: {
                payment: {code: "stripe_us"},
                tax: {behavior: "skip"},
                accounting: {code: "netsuite_main"},
                crm: {behavior: "inherit"}
              }
            }
          end

          before do
            stripe_connection
            netsuite_connection
          end

          it "resolves only the categories given a code" do
            expect(result.connections).to eq(
              "payment" => {behavior: "specific", code: "stripe_us", connection: stripe_connection},
              "tax" => {behavior: "skip", code: nil, connection: nil},
              "accounting" => {behavior: "specific", code: "netsuite_main", connection: netsuite_connection},
              "crm" => {behavior: "inherit", code: nil, connection: nil}
            )
          end
        end
      end
    end
  end
end
