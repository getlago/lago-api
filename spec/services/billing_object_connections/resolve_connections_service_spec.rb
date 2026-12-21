# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingObjectConnections::ResolveConnectionsService do
  subject(:result) { described_class.call(customer:, params:, cache:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let(:cache) { false }

  let_it_be(:gocardless_connection) { create(:gocardless_customer, customer:, code: "gocardless", is_default: true) }
  let_it_be(:xero_connection) { create(:xero_customer, customer:, code: "xero", is_default: true) }

  let_it_be(:stripe_connection) { create(:stripe_customer, customer:, code: "stripe_us", is_default: false) }
  let_it_be(:netsuite_connection) { create(:netsuite_customer, customer:, code: "netsuite_main", is_default: false) }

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
      let(:params) { {connections: {tax: {behavior: "skip"}}} }

      it "fails with customer not found" do
        expect { subject }.to raise_error(BaseService::NotFoundFailure) do |error|
          expect(error.error_code).to eq("customer_not_found")
        end
      end

      context "when connections are empty" do
        let(:params) { {connections: {}} }

        it "returns no connections" do
          expect(result).to be_success
          expect(result.connections).to eq({})
        end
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

          it "resolves the payment provider customer" do
            expect(result).to be_success
            expect(result.connections).to eq({
              "payment" => {behavior: "specific", code: "stripe_us", connection: stripe_connection}
            })
          end
        end

        context "with an integration code" do
          let(:params) { {connections: {accounting: {code: "netsuite_main"}}} }

          it "resolves the integration customer" do
            expect(result.connections).to eq({
              "accounting" => {behavior: "specific", code: "netsuite_main", connection: netsuite_connection}
            })
          end
        end

        context "with the integration code of a Fonoa link" do
          # A customer of its own: the shared one may hold a cached list of its integration customers.
          let(:customer) { create(:customer, organization:) }
          let(:params) { {connections: {tax: {code: "fonoa_main"}}} }
          let(:fonoa_integration) { create(:fonoa_integration, organization:, code: "fonoa_main") }
          let(:fonoa_connection) { create(:fonoa_customer, customer:, integration: fonoa_integration, code: "ignored") }

          before { fonoa_connection }

          it "resolves the Fonoa link" do
            expect(result.connections).to eq({
              "tax" => {behavior: "specific", code: "fonoa_main", connection: fonoa_connection}
            })
          end
        end

        context "with string keys" do
          let(:params) { {"connections" => {"payment" => {"code" => "stripe_us"}}}.with_indifferent_access }

          it "resolves the connection" do
            expect(result.connections).to eq({
              "payment" => {behavior: "specific", code: "stripe_us", connection: stripe_connection}
            })
          end
        end

        context "with skip" do
          let(:params) { {connections: {tax: {behavior: "skip"}}} }

          it "resolves no connection for that category" do
            expect(result).to be_success
            expect(result.connections).to eq({
              "tax" => {behavior: "skip", code: nil, connection: nil}
            })
          end
        end

        context "with inherit" do
          let(:params) { {connections: {payment: {behavior: "inherit"}}} }

          it "does not resolve the customer default connection" do
            expect(result).to be_success
            expect(result.connections).to eq({
              "payment" => {behavior: "inherit", code: nil, connection: nil}
            })
          end
        end

        context "with a blank choice" do
          let(:params) { {connections: {payment: nil, tax: {}, accounting: {code: "netsuite_main"}}} }

          it "skips the blank categories" do
            expect(result).to be_success
            expect(result.connections).to eq({
              "accounting" => {behavior: "specific", code: "netsuite_main", connection: netsuite_connection}
            })
          end
        end

        context "when the code does not exist" do
          let(:params) { {connections: {payment: {code: "does_not_exist"}}} }

          it "resolves no connection" do
            expect { subject }.to raise_error(BaseService::ValidationFailure) do |error|
              expect(error.messages[:connections]).to include("connection_not_found")
            end
          end
        end

        context "when the code belongs to another customer" do
          let(:other_customer) { create(:customer, organization:) }
          let(:params) { {connections: {payment: {code: "stripe_other"}}} }

          before { create(:stripe_customer, customer: other_customer, code: "stripe_other") }

          it "resolves no connection" do
            expect { subject }.to raise_error(BaseService::ValidationFailure) do |error|
              expect(error.messages[:connections]).to include("connection_not_found")
            end
          end
        end

        context "when the code exists in another category" do
          let(:params) { {connections: {crm: {code: "netsuite_main"}}} }

          it "resolves no connection" do
            expect { subject }.to raise_error(BaseService::ValidationFailure) do |error|
              expect(error.messages[:connections]).to include("connection_not_found")
            end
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

    context "when cache is set to true" do
      let(:cache) { true }
      let(:params) do
        {
          connections: {
            payment: {code: "stripe_us"},
            accounting: {code: "netsuite_main"},
            crm: {code: "hubspot"}
          }
        }
      end

      before { create(:hubspot_customer, customer:, code: "hubspot") }

      def count_queries
        count = 0
        counter = ->(_name, _start, _finish, _id, payload) {
          count += 1 unless /SCHEMA|TRANSACTION/.match?(payload[:name].to_s)
        }

        ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { yield }

        count
      end

      it "resolves connections without N+1 queries" do
        customer.reload
        count = count_queries { result }

        expect(count).to eq(2)
      end
    end
  end
end
