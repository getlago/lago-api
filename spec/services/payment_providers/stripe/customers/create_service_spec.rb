# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Stripe::Customers::CreateService do
  let(:create_service) { described_class.new(customer:, payment_provider_id:, params:, async:) }
  let(:stripe_provider) { create(:stripe_provider, organization: customer.organization) }
  let(:payment_provider_id) { stripe_provider.id }
  let(:params) { {provider_customer_id: "id", sync_with_provider: true, provider_payment_methods:} }
  let(:async) { true }
  let(:provider_payment_methods) { %w[card] }

  before_all do
    create_default(:organization)
  end

  let_it_be(:customer) { create(:customer) }

  describe ".call" do
    it "creates a payment_provider_customer" do
      result = create_service.call

      expect(result).to be_success
      expect(result.provider_customer).to be_present
      expect(result.provider_customer.provider_customer_id).to eq("id")
    end

    context "when provider customer is persisted" do
      before do
        create(
          :stripe_customer,
          customer:,
          payment_provider: stripe_provider,
          provider_payment_methods: %w[sepa_debit]
        )
      end

      context "when provider payment methods are present" do
        let(:provider_payment_methods) { %w[card sepa_debit] }

        it "updates payment methods" do
          result = create_service.call

          expect(result.provider_customer.provider_payment_methods).to eq(provider_payment_methods)
        end
      end

      context "when customer_balance is replaced and the funding instructions section is attached" do
        let(:provider_payment_methods) { %w[sepa_debit card] }
        let(:funding_section) do
          create(
            :invoice_custom_section,
            :system_generated,
            organization: customer.organization,
            code: "funding_instructions_#{customer.id}"
          )
        end
        let(:manual_section) { create(:invoice_custom_section, organization: customer.organization) }

        before do
          PaymentProviderCustomers::StripeCustomer.find_by(customer_id: customer.id)
            .update!(provider_payment_methods: %w[customer_balance])
          create(:customer_applied_invoice_custom_section, organization: customer.organization, customer:, invoice_custom_section: funding_section)
          create(:customer_applied_invoice_custom_section, organization: customer.organization, customer:, invoice_custom_section: manual_section)
        end

        it "detaches the funding instructions section and keeps the manual one" do
          result = create_service.call

          expect(result).to be_success
          expect(result.provider_customer.provider_payment_methods).to eq(%w[sepa_debit card])
          updated_customer = Customer.find(customer.id)
          expect(updated_customer.system_generated_invoice_custom_sections).to be_empty
          expect(updated_customer.manual_selected_invoice_custom_sections).to eq([manual_section])
          expect(InvoiceCustomSection.find_by(id: funding_section.id)).to be_present
        end

        it "rolls back the payment methods when the detach fails" do
          allow_any_instance_of(Customer::AppliedInvoiceCustomSection) # rubocop:disable RSpec/AnyInstance
            .to receive(:destroy).and_raise(ActiveRecord::StatementInvalid)

          expect { create_service.call }.to raise_error(ActiveRecord::StatementInvalid)
          expect(PaymentProviderCustomers::StripeCustomer.find_by(customer_id: customer.id).provider_payment_methods)
            .to eq(%w[customer_balance])
          expect(Customer.find(customer.id).system_generated_invoice_custom_sections).to eq([funding_section])
        end

        it "takes the customer's funding instructions lock" do
          allow(Customers::LockService).to receive(:call!).and_call_original

          create_service.call

          expect(Customers::LockService).to have_received(:call!).with(customer:, scope: :funding_instructions)
        end

        it "keeps the customer's skip_invoice_custom_sections setting" do
          expect(Customer.find(customer.id).skip_invoice_custom_sections).to be(false)

          create_service.call

          expect(Customer.find(customer.id).skip_invoice_custom_sections).to be(false)
        end

        context "when the customer's sections are already loaded" do
          let(:loaded_customer) { Customer.find(customer.id) }
          let(:create_service) { described_class.new(customer: loaded_customer, payment_provider_id:, params:, async:) }

          before do
            loaded_customer.system_generated_invoice_custom_sections.load
            loaded_customer.applied_invoice_custom_sections.load
          end

          it "reloads them on the same customer object" do
            create_service.call

            expect(loaded_customer.system_generated_invoice_custom_sections).to be_empty
            expect(loaded_customer.applied_invoice_custom_sections.map(&:invoice_custom_section)).to eq([manual_section])
          end
        end

        context "when the params keep customer_balance" do
          let(:provider_payment_methods) { %w[customer_balance] }

          it "keeps the funding instructions section attached" do
            result = create_service.call

            expect(result).to be_success
            expect(Customer.find(customer.id).system_generated_invoice_custom_sections).to eq([funding_section])
          end
        end

        context "when the new payment methods are refused" do
          # link is only accepted along with card
          let(:provider_payment_methods) { %w[link] }

          it "keeps the funding instructions section attached" do
            result = create_service.call

            expect(result).not_to be_success
            expect(result.error.messages).to eq({provider_payment_methods: ["value_is_invalid"]})
            expect(Customer.find(customer.id).system_generated_invoice_custom_sections).to eq([funding_section])
          end
        end

        context "when the params omit provider_payment_methods" do
          let(:provider_payment_methods) { nil }

          it "keeps the funding instructions section attached" do
            result = create_service.call

            expect(result.provider_customer.provider_payment_methods).to eq(%w[customer_balance])
            expect(Customer.find(customer.id).system_generated_invoice_custom_sections).to eq([funding_section])
          end
        end

        context "when a section with the same code belongs to another organization" do
          let(:other_organization) { create(:organization) }
          let(:other_section) do
            create(
              :invoice_custom_section,
              :system_generated,
              organization: other_organization,
              code: "funding_instructions_#{customer.id}"
            )
          end

          before do
            # attached to this same customer, so only the organization scope keeps it
            create(
              :customer_applied_invoice_custom_section,
              organization: customer.organization,
              customer:,
              invoice_custom_section: other_section
            )
          end

          it "detaches only the section of the customer's organization" do
            create_service.call

            expect(Customer.find(customer.id).system_generated_invoice_custom_sections).to eq([other_section])
          end
        end

        context "when a manual section has the funding instructions code" do
          let(:funding_section) { create(:invoice_custom_section, organization: customer.organization, code: "other_code") }
          let(:manual_section) do
            create(:invoice_custom_section, organization: customer.organization, code: "funding_instructions_#{customer.id}")
          end

          it "keeps the manual section attached" do
            create_service.call

            expect(Customer.find(customer.id).manual_selected_invoice_custom_sections).to match_array([funding_section, manual_section])
          end
        end
      end

      context "when customer_balance is added without provider_customer_id" do
        let(:customer) { create(:customer, payment_provider: "stripe") }
        let(:params) { {provider_payment_methods: %w[customer_balance]} }

        it "enqueues the funding instructions sync" do
          stripe_customer = PaymentProviderCustomers::StripeCustomer.find_by(customer_id: customer.id)

          expect { create_service.call }
            .to have_enqueued_job_after_commit(PaymentProviderCustomers::StripeSyncFundingInstructionsJob).with(stripe_customer)
        end

        context "when the provider customer already has customer_balance" do
          before do
            PaymentProviderCustomers::StripeCustomer.find_by(customer_id: customer.id)
              .update!(provider_payment_methods: %w[customer_balance])
          end

          it "does not enqueue the funding instructions sync" do
            expect { create_service.call }.not_to have_enqueued_job(PaymentProviderCustomers::StripeSyncFundingInstructionsJob)
          end
        end

        context "when the provider customer has no provider_customer_id" do
          before do
            PaymentProviderCustomers::StripeCustomer.find_by(customer_id: customer.id).update!(provider_customer_id: nil)
          end

          it "does not enqueue the funding instructions sync" do
            expect { create_service.call }.not_to have_enqueued_job(PaymentProviderCustomers::StripeSyncFundingInstructionsJob)
          end
        end

        context "when the customer pays through another provider" do
          let(:customer) { create(:customer, payment_provider: "gocardless") }

          it "does not enqueue the funding instructions sync" do
            expect { create_service.call }.not_to have_enqueued_job(PaymentProviderCustomers::StripeSyncFundingInstructionsJob)
          end
        end
      end

      context "when provider payment methods are not present" do
        let(:provider_payment_methods) { nil }

        it "does not update payment methods" do
          result = create_service.call

          expect(result.provider_customer.provider_payment_methods).to eq(%w[sepa_debit])
        end
      end
    end

    context "when provider customer is not persisted" do
      context "when provider payment methods are present" do
        let(:provider_payment_methods) { %w[card sepa_debit] }

        it "saves payment methods" do
          result = create_service.call

          expect(result.provider_customer.provider_payment_methods).to eq(provider_payment_methods)
        end
      end

      context "when provider payment methods are not present" do
        let(:provider_payment_methods) { nil }

        it "saves default payment method" do
          result = create_service.call

          expect(result.provider_customer.provider_payment_methods).to eq(%w[card])
        end
      end

      context "when provider payment methods include customer_balance" do
        let(:customer) { create(:customer, payment_provider: "stripe") }
        let(:provider_payment_methods) { %w[customer_balance] }

        # The sync of a new provider customer is enqueued by PaymentProviderCustomers::StripeService#create.
        it "does not enqueue the funding instructions sync" do
          expect { create_service.call }.not_to have_enqueued_job(PaymentProviderCustomers::StripeSyncFundingInstructionsJob)
        end
      end
    end

    context "when no provider customer id and should create on service" do
      let(:params) do
        {provider_customer_id: nil, sync_with_provider: true, provider_payment_methods: %w[card]}
      end

      it "enqueues a job to create the customer on the provider" do
        expect { create_service.call }.to have_enqueued_job(PaymentProviderCustomers::StripeCreateJob)
      end

      it "does not enqueue FetchDefaultPaymentMethodJob" do
        expect { create_service.call }
          .not_to have_enqueued_job(PaymentProviders::Stripe::Customers::FetchDefaultPaymentMethodJob)
      end
    end

    context "when removing the provider customer id and should create on service" do
      let(:params) do
        {provider_customer_id: nil, sync_with_provider: true}
      end

      let(:stripe_customer) do
        create(
          :stripe_customer,
          customer:,
          payment_provider: stripe_provider
        )
      end

      before { stripe_customer }

      it "updates the provider customer" do
        expect do
          result = create_service.call

          expect(result).to be_success

          expect(result.provider_customer.provider_customer_id).to be_nil
        end.not_to have_enqueued_job(PaymentProviderCustomers::StripeCreateJob)
      end

      it "does not enqueue FetchDefaultPaymentMethodJob" do
        expect { create_service.call }
          .not_to have_enqueued_job(PaymentProviders::Stripe::Customers::FetchDefaultPaymentMethodJob)
      end
    end

    context "when provider customer id is set" do
      let(:params) do
        {provider_customer_id: "id", sync_with_provider:, provider_payment_methods:}
      end

      context "when sync with provider is blank" do
        let(:sync_with_provider) { nil }

        context "when provider customer exists" do
          before do
            create(:stripe_customer, customer:, payment_provider_id:)
          end

          context "when provider payment methods require setup" do
            let(:provider_payment_methods) { %w[card sepa_debit] }

            it "generates checkout url" do
              result = nil
              expect do
                result = create_service.call
              end.to have_enqueued_job_after_commit(PaymentProviderCustomers::StripeCheckoutUrlJob).with do |stripe_customer|
                expect(stripe_customer).to eq(result.provider_customer)
              end
            end
          end

          context "when provider payment methods do not require setup" do
            let(:provider_payment_methods) { %w[crypto] }

            it "does not generate checkout url" do
              expect { create_service.call }.not_to have_enqueued_job(PaymentProviderCustomers::StripeCheckoutUrlJob)
            end
          end

          it "does not create customer" do
            expect { create_service.call }.not_to have_enqueued_job(PaymentProviderCustomers::StripeCreateJob)
          end

          it "enqueues FetchDefaultPaymentMethodJob" do
            expect { create_service.call }
              .to have_enqueued_job(PaymentProviders::Stripe::Customers::FetchDefaultPaymentMethodJob)
          end
        end

        context "when the customer only has a connection to another stripe provider", skip: "Needs payment_provider_customers unique on (customer_id, payment_provider_id) instead of (customer_id, type)." do
          let(:customer) { create(:customer, organization: create(:organization, feature_flags: ["multi_connection"])) }
          let(:other_provider) { create(:stripe_provider, organization: customer.organization) }
          let(:other_connection) do
            create(:stripe_customer, customer:, payment_provider: other_provider, provider_customer_id: "other_id")
          end

          before { other_connection }

          it "does not update it" do
            create_service.call

            expect(other_connection.reload.provider_customer_id).to eq("other_id")
          end
        end

        context "when provider customer does not exist" do
          it "does not generate checkout url" do
            expect { create_service.call }.not_to have_enqueued_job(PaymentProviderCustomers::StripeCheckoutUrlJob)
          end

          it "does not create customer" do
            expect { create_service.call }.not_to have_enqueued_job(PaymentProviderCustomers::StripeCreateJob)
          end
        end
      end

      context "when sync with provider is true" do
        let(:sync_with_provider) { true }
        let(:provider) { create(:stripe_provider, organization: customer.organization) }

        it "does not generate checkout url" do
          expect { create_service.call }.not_to have_enqueued_job(PaymentProviderCustomers::StripeCheckoutUrlJob)
        end

        it "does not enqueue a job to create the customer on the provider" do
          expect { create_service.call }.not_to have_enqueued_job(PaymentProviderCustomers::StripeCreateJob)
        end
      end
    end

    context "when the connection pays with a shared payment token" do
      let(:create_service) { described_class.new(customer:, payment_provider_id:, params:, async:, allow_shared_payment_token: true) }
      let(:params) { {provider_customer_id: "id", provider_payment_methods: %w[shared_payment_token]} }

      it "does not fetch a payment method from Stripe" do
        expect { create_service.call }
          .not_to have_enqueued_job(PaymentProviders::Stripe::Customers::FetchDefaultPaymentMethodJob)
      end

      context "when the caller does not allow it" do
        let(:create_service) { described_class.new(customer:, payment_provider_id:, params:, async:) }

        it "returns an error without saving the connection" do
          result = create_service.call

          expect(result).not_to be_success
          expect(result.error.messages[:provider_payment_methods]).to eq(["value_is_invalid"])
          expect(PaymentProviderCustomers::StripeCustomer.where(customer:)).to be_empty
        end

        context "when the connection already pays with a shared payment token" do
          before do
            create(:stripe_customer, customer:, payment_provider: stripe_provider, provider_payment_methods: %w[shared_payment_token])
          end

          it "keeps it" do
            expect(create_service.call).to be_success
          end
        end
      end
    end
  end
end
