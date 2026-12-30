# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviderCustomers::CreateOrUpdateDefaultService do
  subject(:result) { described_class.call(customer:, params:, new_customer:, api_version:) }

  let(:organization) { create(:organization, feature_flags:) }
  let(:feature_flags) { [] }
  let(:new_customer) { false }
  let(:api_version) { :v2 }
  let(:source) { "api" }

  let(:customer) { create(:customer, organization:, payment_provider: nil, payment_provider_code: nil) }
  let(:stripe_provider) { create(:stripe_provider, organization:, code: "stripe_eu") }
  let(:gocardless_provider) { create(:gocardless_provider, organization:, code: "gocardless_eu") }

  before do
    CurrentContext.source = source
    stripe_provider
    gocardless_provider
    allow(Stripe::Customer).to receive(:update)
  end

  shared_context "with a default stripe connection" do
    let(:customer) { create(:customer, organization:, payment_provider: "stripe", payment_provider_code: "stripe_eu") }
    let(:stripe_connection) do
      create(:stripe_customer, customer:, payment_provider: stripe_provider, provider_customer_id: "cus_1", is_default: true)
    end
    let(:payment_method) { create(:payment_method, payment_provider_customer: stripe_connection) }

    before { payment_method }
  end

  shared_context "with an additional gocardless connection" do
    let(:gocardless_connection) do
      create(:gocardless_customer, customer:, payment_provider: gocardless_provider, provider_customer_id: "gc_1")
    end
    let(:gocardless_payment_method) do
      create(:payment_method, payment_provider_customer: gocardless_connection, provider_method_id: "mandate_1", is_default: false)
    end

    before { gocardless_payment_method }
  end

  shared_examples "leaves the customer without connection" do
    it "does not create a connection nor set the customer payment provider" do
      expect { result }.not_to change(PaymentProviderCustomers::BaseCustomer, :count)

      expect(result).to be_success
      expect(result.payment_provider_customer).to be_nil
      expect(customer.reload).to have_attributes(payment_provider: nil, payment_provider_code: nil)
    end
  end

  shared_examples "creates the default stripe connection" do
    it "creates the default connection and points the customer to its provider" do
      expect(result).to be_success

      connection = customer.payment_provider_customers.sole
      expect(result.payment_provider_customer).to eq(connection)
      expect(connection).to be_a(PaymentProviderCustomers::StripeCustomer)
      expect(connection).to have_attributes(
        payment_provider_id: stripe_provider.id,
        code: "stripe_eu",
        provider_customer_id: "cus_new",
        is_default: true
      )
      expect(customer.reload).to have_attributes(payment_provider: "stripe", payment_provider_code: "stripe_eu")
    end
  end

  describe "#call" do
    context "with a new customer" do
      let(:new_customer) { true }

      [[], ["multi_connection"]].each do |flags|
        context "with feature flags #{flags}" do
          let(:feature_flags) { flags }

          context "when params are nil" do
            let(:params) { nil }

            it_behaves_like "leaves the customer without connection"
          end

          context "when params are empty" do
            let(:params) { {} }

            it_behaves_like "leaves the customer without connection"
          end

          context "when the payment provider is nil" do
            let(:params) { {payment_provider: nil} }

            it_behaves_like "leaves the customer without connection"
          end

          context "when the payment provider is not supported" do
            let(:params) { {payment_provider: "foo", payment_provider_code: "stripe_eu"} }

            it_behaves_like "leaves the customer without connection"
          end

          context "with a provider_customer_id" do
            let(:params) { {payment_provider: "stripe", payment_provider_code: "stripe_eu", provider_customer_id: "cus_new"} }

            it_behaves_like "creates the default stripe connection"

            it "does not update the customer on the provider" do
              result

              expect(Stripe::Customer).not_to have_received(:update)
            end
          end

          context "without a code when the organization has one provider of the type" do
            let(:params) { {payment_provider: "stripe", provider_customer_id: "cus_new"} }

            it_behaves_like "creates the default stripe connection"
          end

          context "with sync_with_provider" do
            let(:params) { {payment_provider: "stripe", payment_provider_code: "stripe_eu", sync_with_provider: true} }

            it "creates the connection and enqueues the creation on the provider" do
              expect(result).to be_success

              expect(result.payment_provider_customer).to have_attributes(
                provider_customer_id: nil,
                sync_with_provider: true,
                is_default: true
              )
              expect(PaymentProviderCustomers::StripeCreateJob).to have_been_enqueued.with(result.payment_provider_customer)
            end

            context "with sync" do
              let(:params) { super().merge(sync: true) }

              before { allow(Stripe::Customer).to receive(:create).and_return(Stripe::Customer.construct_from(id: "cus_synced")) }

              it "creates the customer on the provider synchronously" do
                expect(result).to be_success

                expect(result.payment_provider_customer.reload).to have_attributes(provider_customer_id: "cus_synced", is_default: true)
                expect(PaymentProviderCustomers::StripeCreateJob).not_to have_been_enqueued
              end
            end
          end

          context "with provider_payment_methods" do
            let(:params) { {payment_provider: "stripe", provider_customer_id: "cus_new", provider_payment_methods: %w[sepa_debit]} }

            it "stores them on the connection" do
              expect(result).to be_success
              expect(result.payment_provider_customer.provider_payment_methods).to eq(%w[sepa_debit])
            end

            context "when they are invalid" do
              let(:params) { super().merge(provider_payment_methods: %w[foo]) }

              it "returns a validation failure without creating a connection" do
                expect { result }.not_to change(PaymentProviderCustomers::BaseCustomer, :count)

                expect(result).to be_failure
                expect(result.error).to be_a(BaseService::ValidationFailure)
                expect(result.error.messages.keys).to eq([:provider_payment_methods])
              end
            end
          end

          context "when the code matches no provider" do
            let(:params) { {payment_provider: "stripe", payment_provider_code: "unknown", provider_customer_id: "cus_new"} }

            it "stores the type and the code without creating a connection" do
              expect { result }.not_to change(PaymentProviderCustomers::BaseCustomer, :count)

              expect(result).to be_success
              expect(result.payment_provider_customer).to be_nil
              expect(customer.reload).to have_attributes(payment_provider: "stripe", payment_provider_code: "unknown")
            end
          end

          context "when the code belongs to a provider of another organization" do
            let(:params) { {payment_provider: "stripe", payment_provider_code: "stripe_other", provider_customer_id: "cus_new"} }

            before { create(:stripe_provider, organization: create(:organization), code: "stripe_other") }

            it "does not create a connection" do
              expect { result }.not_to change(PaymentProviderCustomers::BaseCustomer, :count)
              expect(result.payment_provider_customer).to be_nil
            end
          end
        end
      end
    end

    context "with an existing customer without connection" do
      let(:params) { {payment_provider: "stripe", payment_provider_code: "stripe_eu", provider_customer_id: "cus_new"} }

      [[], ["multi_connection"]].each do |flags|
        context "with feature flags #{flags}" do
          let(:feature_flags) { flags }

          it_behaves_like "creates the default stripe connection"

          it "updates the customer on the provider" do
            result

            expect(Stripe::Customer).to have_received(:update).with("cus_new", anything, anything).once
          end

          context "with api version v1" do
            let(:api_version) { :v1 }

            it_behaves_like "creates the default stripe connection"

            it "does not update the customer on the provider" do
              result

              expect(Stripe::Customer).not_to have_received(:update)
            end
          end

          context "when params are empty" do
            let(:params) { {} }

            it_behaves_like "leaves the customer without connection"
          end

          context "when the payment provider is nil" do
            let(:params) { {payment_provider: nil} }

            it_behaves_like "leaves the customer without connection"
          end
        end
      end

      context "when payment_provider is missing" do
        let(:params) { {provider_customer_id: "cus_new"} }
        let(:gocardless_provider) { nil }

        it "does not create a connection" do
          pending("Raises NoMethodError: the only provider of the organization is resolved, but there is no type to build the connection with.")

          expect(result).to be_success
          expect(result.payment_provider_customer).to be_nil
          expect(customer.reload).to have_attributes(payment_provider: nil, payment_provider_code: nil)
        end
      end
    end

    context "when updating the default connection" do
      include_context "with a default stripe connection"

      let(:params) { {payment_provider: "stripe", payment_provider_code: "stripe_eu", provider_customer_id: "cus_2"} }

      [[], ["multi_connection"]].each do |flags|
        %i[v1 v2].each do |version|
          context "with feature flags #{flags} and api version #{version}" do
            let(:feature_flags) { flags }
            let(:api_version) { version }

            it "updates the connection in place and keeps its payment methods" do
              expect { result }.not_to change(PaymentProviderCustomers::BaseCustomer, :count)

              expect(result).to be_success
              expect(result.payment_provider_customer).to eq(stripe_connection)
              expect(stripe_connection.reload).to have_attributes(provider_customer_id: "cus_2", is_default: true)
              expect(payment_method.reload).not_to be_discarded
              expect(Stripe::Customer).to have_received(:update).with("cus_2", anything, anything)
            end

            context "when params are empty" do
              let(:params) { {} }

              it "keeps the connection, its payment methods and the customer payment provider" do
                pending("The payment methods of the connection are discarded when no provider is resolved from the params.") if flags.empty?

                expect(result).to be_success
                expect(result.payment_provider_customer).to eq(stripe_connection)
                expect(stripe_connection.reload).to have_attributes(provider_customer_id: "cus_1", is_default: true)
                expect(customer.reload).to have_attributes(payment_provider: "stripe", payment_provider_code: "stripe_eu")
                expect(payment_method.reload).not_to be_discarded
              end
            end
          end
        end
      end

      context "when the provider refuses the update" do
        before do
          allow(Stripe::Customer).to receive(:update)
            .and_raise(Stripe::InvalidRequestError.new("No such customer", "id", code: "resource_missing"))
        end

        it "returns the third party failure" do
          expect(result).to be_failure
          expect(result.error).to be_a(BaseService::ThirdPartyFailure)
          expect(result.error.error_code).to eq("resource_missing")
        end
      end

      context "when the connection is invalid" do
        let(:params) { super().merge(provider_payment_methods: %w[foo]) }

        it "returns a validation failure and keeps the connection as the default" do
          expect(result).to be_failure
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(stripe_connection.reload).to have_attributes(provider_customer_id: "cus_1", is_default: true)
        end
      end
    end

    context "when switching to a provider of another type" do
      include_context "with a default stripe connection"

      let(:params) { {payment_provider: "gocardless", payment_provider_code: "gocardless_eu", provider_customer_id: "gc_new"} }

      before { allow(PaymentProviderCustomers::UpdateService).to receive(:call!) }

      [[], ["multi_connection"]].each do |flags|
        %i[v1 v2].each do |version|
          context "with feature flags #{flags} and api version #{version}" do
            let(:feature_flags) { flags }
            let(:api_version) { version }

            it "creates the new default connection and keeps the old one" do
              expect(result).to be_success

              connection = result.payment_provider_customer
              expect(connection).to be_a(PaymentProviderCustomers::GocardlessCustomer)
              expect(connection.reload).to have_attributes(
                payment_provider_id: gocardless_provider.id,
                provider_customer_id: "gc_new",
                is_default: true
              )
              expect(stripe_connection.reload).to have_attributes(is_default: false, deleted_at: nil)
              expect(customer.reload).to have_attributes(payment_provider: "gocardless", payment_provider_code: "gocardless_eu")
            end
          end
        end
      end

      %i[v1 v2].each do |version|
        context "with api version #{version}" do
          let(:api_version) { version }

          it "discards the payment methods of the old connection" do
            expect(result).to be_success
            expect(payment_method.reload).to be_discarded
          end

          context "with multi_connection" do
            let(:feature_flags) { ["multi_connection"] }

            it "keeps the payment methods of the old connection" do
              expect(result).to be_success
              expect(payment_method.reload).not_to be_discarded
            end
          end
        end
      end

      context "when the request comes from GraphQL" do
        let(:source) { "graphql" }

        it "keeps the payment methods of the old connection" do
          expect(result).to be_success
          expect(payment_method.reload).not_to be_discarded
        end
      end

      context "with multi_connection when the customer already has a connection to the provider" do
        include_context "with an additional gocardless connection"

        let(:feature_flags) { ["multi_connection"] }

        it "makes the existing connection the default one" do
          expect { result }.not_to change(PaymentProviderCustomers::BaseCustomer, :count)

          expect(result).to be_success
          expect(result.payment_provider_customer).to eq(gocardless_connection)
          expect(gocardless_connection.reload).to have_attributes(provider_customer_id: "gc_new", is_default: true)
          expect(stripe_connection.reload).to have_attributes(is_default: false, deleted_at: nil)
          expect(gocardless_payment_method.reload).not_to be_discarded
        end
      end

      context "when only the code of the other provider is sent" do
        let(:api_version) { :v1 }
        let(:params) { {payment_provider_code: "gocardless_eu"} }

        it "keeps the stored provider and code" do
          pending("The code is stored next to the previous provider type, which it does not belong to.")

          expect(result).to be_success
          expect(customer.reload).to have_attributes(payment_provider: "stripe", payment_provider_code: "stripe_eu")
        end
      end
    end

    context "when switching to another provider of the same type" do
      include_context "with a default stripe connection"

      let(:stripe_us_provider) { create(:stripe_provider, organization:, code: "stripe_us") }
      let(:params) { {payment_provider: "stripe", payment_provider_code: "stripe_us", provider_customer_id: "cus_us"} }

      before { stripe_us_provider }

      %i[v1 v2].each do |version|
        context "with api version #{version}" do
          let(:api_version) { version }

          it "reuses the connection and discards its payment methods" do
            expect { result }.not_to change(PaymentProviderCustomers::BaseCustomer, :count)

            expect(result).to be_success
            expect(result.payment_provider_customer).to eq(stripe_connection)
            expect(stripe_connection.reload).to have_attributes(provider_customer_id: "cus_us", is_default: true)
            expect(customer.reload).to have_attributes(payment_provider: "stripe", payment_provider_code: "stripe_us")
            expect(payment_method.reload).to be_discarded
          end

          context "with multi_connection" do
            let(:feature_flags) { ["multi_connection"] }

            it "creates a new default connection and keeps the old one with its payment methods" do
              pending("Needs payment_provider_customers unique on (customer_id, payment_provider_id) instead of (customer_id, type).")

              expect(result).to be_success
              expect(result.payment_provider_customer.reload).to have_attributes(
                payment_provider_id: stripe_us_provider.id,
                provider_customer_id: "cus_us",
                is_default: true
              )
              expect(stripe_connection.reload).to have_attributes(provider_customer_id: "cus_1", is_default: false, deleted_at: nil)
              expect(payment_method.reload).not_to be_discarded
            end
          end
        end
      end

      context "when the code is not sent" do
        let(:api_version) { :v1 }
        let(:params) { {payment_provider: "stripe", provider_customer_id: "cus_2"} }

        it "keeps the stored code and the payment methods" do
          pending("The stored code is not used to find the provider, so the code is cleared and the update fails with payment_provider_code_missing.")

          expect(result).to be_success
          expect(customer.reload.payment_provider_code).to eq("stripe_eu")
          expect(payment_method.reload).not_to be_discarded
        end
      end
    end

    context "when removing the payment provider" do
      include_context "with a default stripe connection"

      let(:params) { {payment_provider: nil, payment_provider_code: "stripe_eu"} }

      [[], ["multi_connection"]].each do |flags|
        %i[v1 v2].each do |version|
          context "with feature flags #{flags} and api version #{version}" do
            let(:feature_flags) { flags }
            let(:api_version) { version }

            it "discards the default connection with its payment methods and clears the customer payment provider" do
              expect(result).to be_success

              expect(stripe_connection.reload).to be_discarded
              expect(stripe_connection).not_to be_is_default
              expect(payment_method.reload).to be_discarded
              expect(customer.reload).to have_attributes(payment_provider: nil, payment_provider_code: nil, provider_customer: nil)
            end

            it "returns no connection" do
              pending("The discarded connection stays loaded on the customer, so it is returned.") if flags.any?

              expect(result.payment_provider_customer).to be_nil
            end
          end
        end
      end

      context "with multi_connection when the customer has another connection" do
        include_context "with an additional gocardless connection"

        let(:feature_flags) { ["multi_connection"] }

        it "keeps the other connection and its payment methods" do
          expect(result).to be_success

          expect(stripe_connection.reload).to be_discarded
          expect(gocardless_connection.reload).not_to be_discarded
          expect(gocardless_payment_method.reload).not_to be_discarded
        end
      end
    end

    context "when the payment provider is not supported" do
      include_context "with a default stripe connection"

      let(:params) { {payment_provider: "foo", payment_provider_code: "stripe_eu"} }

      it "clears the customer payment provider and keeps the connection" do
        expect(result).to be_success
        expect(result.payment_provider_customer).to be_nil
        expect(customer.reload).to have_attributes(payment_provider: nil, payment_provider_code: nil)
        expect(stripe_connection.reload).to have_attributes(is_default: false, deleted_at: nil)
      end
    end
  end
end
