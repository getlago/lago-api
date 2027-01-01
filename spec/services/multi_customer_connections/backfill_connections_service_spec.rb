# frozen_string_literal: true

require "rails_helper"

RSpec.describe MultiCustomerConnections::BackfillConnectionsService do
  subject(:result) { described_class.call(organization:, dry_run:, batch_size:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:, payment_provider: "stripe") }
  let(:dry_run) { false }
  let(:batch_size) { 1000 }

  describe "#call" do
    context "with a payment_provider_customer missing a code" do
      let(:provider) { create(:stripe_provider, organization:, code: "stripe_eu") }
      let(:pp_customer) do
        # Simulate a legacy row: the model now derives code on save, so null it directly.
        create(:stripe_customer, customer:, organization:, payment_provider: provider).tap do |pp|
          pp.update_columns(code: nil, is_default: false) # rubocop:disable Rails/SkipsModelValidations
        end
      end

      before { pp_customer }

      it "sets the code from the payment provider and marks it default" do
        expect(result.summary[:payment_codes_set]).to eq(1)
        expect(result.summary[:payment_defaults_set]).to eq(1)

        pp_customer.reload
        expect(pp_customer.code).to eq("stripe_eu")
        expect(pp_customer.is_default).to be(true)
      end

      context "when the row has no payment provider" do
        let(:pp_customer) { create(:stripe_customer, customer:, organization:, payment_provider: nil, code: nil, is_default: false) }

        it "leaves the code nil" do
          expect(result.summary[:payment_codes_set]).to eq(0)
          expect(pp_customer.reload.code).to be_nil
        end
      end

      context "when a code is already set" do
        let(:pp_customer) { create(:stripe_customer, customer:, organization:, payment_provider: provider, code: "existing", is_default: false) }

        it "does not overwrite it" do
          expect(result.summary[:payment_codes_set]).to eq(0)
          expect(pp_customer.reload.code).to eq("existing")
        end
      end
    end

    context "when the customer's only payment connection does not match its payment provider" do
      let(:provider) { create(:stripe_provider, organization:, code: "stripe_eu") }
      let(:pp_customer) { create(:stripe_customer, customer:, organization:, payment_provider: provider, is_default: false) }

      before { pp_customer }

      context "when the customer has no payment provider" do
        let(:customer) { create(:customer, organization:, payment_provider: nil, payment_provider_code: nil) }

        it "sets no default and records a conflict" do
          expect(result.summary).to eq({payment_default_conflicts: 1})
          expect(pp_customer.reload.is_default).to be(false)
        end
      end

      context "when the customer has another payment provider" do
        let(:customer) { create(:customer, organization:, payment_provider: "gocardless") }

        it "sets no default and records a conflict" do
          expect(result.summary).to eq({payment_default_conflicts: 1})
          expect(pp_customer.reload.is_default).to be(false)
        end
      end

      context "when the customer has another payment provider code" do
        let(:customer) { create(:customer, organization:, payment_provider: "stripe", payment_provider_code: "stripe_us") }

        it "sets no default and records a conflict" do
          expect(result.summary).to eq({payment_default_conflicts: 1})
          expect(pp_customer.reload.is_default).to be(false)
        end
      end
    end

    context "with an integration_customer missing code and category" do
      let(:integration) { create(:netsuite_integration, organization:, code: "netsuite_eu") }
      let(:int_customer) do
        # Simulate a legacy row: the model now derives code/category on save, so null them directly.
        create(:netsuite_customer, customer:, organization:, integration:).tap do |ic|
          ic.update_columns(code: nil, category: nil, is_default: false) # rubocop:disable Rails/SkipsModelValidations
        end
      end

      before { int_customer }

      it "sets code, derives category from the STI type, and marks it default" do
        expect(result.summary[:integration_codes_set]).to eq(1)
        expect(result.summary[:integration_categories_set]).to eq(1)
        expect(result.summary[:integration_defaults_set]).to eq(1)

        int_customer.reload
        expect(int_customer.code).to eq("netsuite_eu")
        expect(int_customer.category).to eq("accounting")
        expect(int_customer.is_default).to be(true)
      end
    end

    context "with a Fonoa integration_customer missing code and category" do
      let(:integration) { create(:fonoa_integration, organization:, code: "fonoa_eu") }
      let(:int_customer) do
        create(:fonoa_customer, customer:, organization:, integration:).tap do |ic|
          ic.update_columns(code: nil, category: nil) # rubocop:disable Rails/SkipsModelValidations
        end
      end

      before { int_customer }

      it "sets the code from the integration and derives the category" do
        expect(result.summary[:integration_codes_set]).to eq(1)
        expect(result.summary[:integration_categories_set]).to eq(1)

        int_customer.reload
        expect(int_customer.code).to eq("fonoa_eu")
        expect(int_customer.category).to eq("tax")
      end
    end

    context "with a QuickBooks integration_customer missing code and category" do
      let(:integration) { create(:quickbooks_integration, organization:, code: "quickbooks_us") }
      let(:int_customer) do
        # Simulate a legacy row: skipping validation skips the callbacks that derive code and category.
        build(:quickbooks_customer, customer:, organization:, integration:, category: nil, code: nil, is_default: false).tap do |ic|
          ic.save!(validate: false)
        end
      end

      before { int_customer }

      it "sets the code, derives the accounting category and marks it default" do
        expect(result.summary[:integration_codes_set]).to eq(1)
        expect(result.summary[:integration_categories_set]).to eq(1)
        expect(result.summary[:integration_defaults_set]).to eq(1)

        int_customer.reload
        expect(int_customer.code).to eq("quickbooks_us")
        expect(int_customer.category).to eq("accounting")
        expect(int_customer.is_default).to be(true)
      end
    end

    context "with an integration_customer whose type CATEGORY_BY_TYPE maps to accounting" do
      let(:integration) { create(:hubspot_integration, organization:, code: "hubspot_eu") }
      let(:int_customer) do
        # Simulate a legacy row: skipping validation skips the callbacks that derive code and category.
        build(:hubspot_customer, customer:, organization:, integration:, category: nil, is_default: false).tap do |ic|
          ic.save!(validate: false)
        end
      end

      before do
        int_customer
        stub_const(
          "IntegrationCustomers::BaseCustomer::CATEGORY_BY_TYPE",
          IntegrationCustomers::BaseCustomer::CATEGORY_BY_TYPE.merge("IntegrationCustomers::HubspotCustomer" => "accounting")
        )
      end

      it "derives the category from the model map" do
        expect(result.summary[:integration_categories_set]).to eq(1)
        expect(result.summary[:integration_defaults_set]).to eq(1)

        int_customer.reload
        expect(int_customer.category).to eq("accounting")
        expect(int_customer.is_default).to be(true)
      end
    end

    context "with an integration_customer whose type is absent from CATEGORY_BY_TYPE" do
      let(:integration) { create(:netsuite_integration, organization:, code: "netsuite_eu") }
      let(:int_customer) do
        # Simulate a legacy row: skipping validation skips the callbacks that derive code and category.
        build(:netsuite_customer, customer:, organization:, integration:, category: nil, is_default: false).tap do |ic|
          ic.save!(validate: false)
        end
      end

      before do
        int_customer
        stub_const(
          "IntegrationCustomers::BaseCustomer::CATEGORY_BY_TYPE",
          IntegrationCustomers::BaseCustomer::CATEGORY_BY_TYPE.except("IntegrationCustomers::NetsuiteCustomer")
        )
      end

      it "leaves the category nil and sets no default" do
        expect(result.summary[:integration_categories_set]).to eq(0)
        expect(result.summary[:integration_defaults_set]).to eq(0)

        int_customer.reload
        expect(int_customer.category).to be_nil
        expect(int_customer.is_default).to be(false)
      end
    end

    context "when the backfill already ran (idempotency)" do
      let(:provider) { create(:stripe_provider, organization:, code: "stripe_eu") }
      let(:integration) { create(:anrok_integration, organization:, code: "anrok_eu") }

      before do
        create(:stripe_customer, customer:, organization:, payment_provider: provider, code: "stripe_eu", is_default: true)
        create(:anrok_customer, customer:, organization:, integration:, code: "anrok_eu", category: "tax", is_default: true)
      end

      it "changes nothing" do
        expect(result.summary.values).to all(be_zero)
      end
    end

    context "when a customer has more than one connection in a category" do
      let(:integration_a) { create(:netsuite_integration, organization:, code: "netsuite_a") }
      let(:integration_b) { create(:xero_integration, organization:, code: "xero_b") }
      let(:netsuite_connection) { create(:netsuite_customer, customer:, organization:, integration: integration_a, is_default: false) }
      let(:xero_connection) { create(:xero_customer, customer:, organization:, integration: integration_b, is_default: false) }
      let(:connections) { [netsuite_connection, xero_connection] }

      before do
        # Simulate legacy rows: the model now derives code/category on save, so null them directly.
        connections.each { it.update_columns(code: nil, category: nil) } # rubocop:disable Rails/SkipsModelValidations
      end

      it "backfills codes/categories and marks the first one by id default, as accounting_kind.first resolves it" do
        expect(result.summary).to eq(
          integration_codes_set: 2,
          integration_categories_set: 2,
          integration_defaults_set: 1
        )

        expect(IntegrationCustomers::BaseCustomer.where(customer:, is_default: true)).to eq([connections.min_by(&:id)])
      end

      context "when one of them is already the default" do
        let(:xero_connection) { create(:xero_customer, customer:, organization:, integration: integration_b, is_default: true) }

        it "keeps it and sets no other default" do
          expect(result.summary[:integration_defaults_set]).to eq(0)

          expect(IntegrationCustomers::BaseCustomer.where(customer:, is_default: true)).to eq([xero_connection])
        end
      end

      context "when the connections belong to different categories" do
        let(:xero_connection) { create(:anrok_customer, customer:, organization:, is_default: false) }

        it "marks each one default in its own category" do
          expect(result.summary[:integration_defaults_set]).to eq(2)

          expect(connections.map { it.reload.is_default }).to all(be(true))
        end
      end
    end

    context "when a customer has several CRM connections" do
      let(:hubspot_connection) { create(:hubspot_customer, customer:, organization:, is_default: false) }
      let(:salesforce_connection) { create(:salesforce_customer, customer:, organization:, is_default: false) }

      before do
        hubspot_connection
        salesforce_connection
      end

      it "sets no default and records a conflict" do
        expect(result.summary[:integration_defaults_set]).to eq(0)
        expect(result.summary[:integration_default_conflicts]).to eq(1)

        expect(IntegrationCustomers::BaseCustomer.where(customer:, is_default: true)).to be_empty
      end

      context "when the customer has a single CRM connection" do
        let(:salesforce_connection) { nil }

        it "marks it default" do
          expect(result.summary[:integration_defaults_set]).to eq(1)
          expect(hubspot_connection.reload.is_default).to be(true)
        end
      end
    end

    context "when the category column disagrees with the type" do
      let(:netsuite_connection) { create(:netsuite_customer, customer:, organization:, is_default: false) }
      let(:xero_connection) { create(:xero_customer, customer:, organization:, is_default: false) }
      let(:connections) { [netsuite_connection, xero_connection] }

      before do
        connections.max_by(&:id).update_columns(category: "crm") # rubocop:disable Rails/SkipsModelValidations
      end

      it "groups by the category derived from the type" do
        expect(result.summary[:integration_defaults_set]).to eq(1)
        expect(result.summary[:integration_default_conflicts]).to eq(0)

        expect(IntegrationCustomers::BaseCustomer.where(customer:, is_default: true)).to eq([connections.min_by(&:id)])
      end
    end

    context "when a customer has several payment connections" do
      let(:customer) { create(:customer, organization:, payment_provider: nil) }
      let(:stripe_provider) { create(:stripe_provider, organization:, code: "stripe_eu") }
      let(:gocardless_provider) { create(:gocardless_provider, organization:, code: "gocardless_eu") }
      let(:stripe_connection) { create(:stripe_customer, customer:, organization:, payment_provider: stripe_provider, is_default: false) }
      let(:gocardless_connection) { create(:gocardless_customer, customer:, organization:, payment_provider: gocardless_provider, is_default: false) }

      before do
        stripe_connection
        gocardless_connection
      end

      it "sets no default and records a conflict when the customer has no payment provider" do
        expect(result.summary[:payment_defaults_set]).to eq(0)
        expect(result.summary[:payment_default_conflicts]).to eq(1)

        expect(PaymentProviderCustomers::BaseCustomer.where(customer:, is_default: true)).to be_empty
      end

      context "when the customer's payment provider and code match one of them" do
        let(:customer) do
          create(:customer, organization:, payment_provider: "gocardless", payment_provider_code: "gocardless_eu")
        end

        it "marks that one default" do
          expect(result.summary[:payment_defaults_set]).to eq(1)
          expect(result.summary[:payment_default_conflicts]).to eq(0)

          expect(PaymentProviderCustomers::BaseCustomer.where(customer:, is_default: true)).to eq([gocardless_connection])
        end
      end

      context "when the customer's payment provider matches one of them and it has no code" do
        let(:customer) { create(:customer, organization:, payment_provider: "gocardless", payment_provider_code: nil) }

        it "marks that one default, as Customer#provider_customer resolves it" do
          expect(result.summary[:payment_defaults_set]).to eq(1)

          expect(PaymentProviderCustomers::BaseCustomer.where(customer:, is_default: true)).to eq([gocardless_connection])
        end
      end

      context "when the customer has a payment provider code but no payment provider" do
        let(:customer) do
          create(:customer, organization:, payment_provider: nil, payment_provider_code: "gocardless_eu")
        end

        it "marks the connection with that code default" do
          expect(result.summary[:payment_defaults_set]).to eq(1)

          expect(PaymentProviderCustomers::BaseCustomer.where(customer:, is_default: true)).to eq([gocardless_connection])
        end
      end

      context "when the customer is deleted" do
        let(:customer) do
          create(:customer, organization:, payment_provider: "gocardless", payment_provider_code: "gocardless_eu")
        end

        before { customer.discard! }

        it "marks the matching connection default" do
          expect(result.summary[:payment_defaults_set]).to eq(1)

          expect(PaymentProviderCustomers::BaseCustomer.where(customer_id: customer.id, is_default: true)).to eq([gocardless_connection])
        end
      end

      context "when dry_run is true and the codes are not set yet" do
        let(:dry_run) { true }
        let(:customer) do
          create(:customer, organization:, payment_provider: "gocardless", payment_provider_code: "gocardless_eu")
        end

        before do
          # Simulate legacy rows: the model now derives code on save, so null it directly.
          [stripe_connection, gocardless_connection].each { it.update_columns(code: nil) } # rubocop:disable Rails/SkipsModelValidations
        end

        it "counts the default the live run would set, without persisting" do
          expect(result.summary).to eq({payment_codes_set: 2, payment_defaults_set: 1})

          expect(PaymentProviderCustomers::BaseCustomer.where(customer:, is_default: true)).to be_empty
          expect(gocardless_connection.reload.code).to be_nil
        end
      end

      context "when the customer's payment provider matches one of them but its code does not" do
        let(:customer) do
          create(:customer, organization:, payment_provider: "gocardless", payment_provider_code: "gocardless_us")
        end

        it "sets no default and records a conflict" do
          expect(result.summary[:payment_defaults_set]).to eq(0)
          expect(result.summary[:payment_default_conflicts]).to eq(1)

          expect(PaymentProviderCustomers::BaseCustomer.where(customer:, is_default: true)).to be_empty
        end
      end

      context "when the customer's payment provider matches none of them" do
        let(:customer) { create(:customer, organization:, payment_provider: "adyen") }

        it "sets no default and records a conflict" do
          expect(result.summary[:payment_defaults_set]).to eq(0)
          expect(result.summary[:payment_default_conflicts]).to eq(1)

          expect(PaymentProviderCustomers::BaseCustomer.where(customer:, is_default: true)).to be_empty
        end
      end

      context "when one of them is the default" do
        let(:gocardless_connection) { create(:gocardless_customer, customer:, organization:, is_default: true) }

        it "changes nothing" do
          expect(result.summary.values).to all(be_zero)
          expect(stripe_connection.reload.is_default).to be(false)
        end
      end

      context "when the other one is soft-deleted" do
        let(:customer) { create(:customer, organization:, payment_provider: "stripe", payment_provider_code: "stripe_eu") }

        before { gocardless_connection.discard! }

        it "marks the remaining one default" do
          expect(result.summary[:payment_defaults_set]).to eq(1)
          expect(result.summary[:payment_default_conflicts]).to eq(0)

          expect(stripe_connection.reload.is_default).to be(true)
          expect(gocardless_connection.reload.is_default).to be(false)
        end
      end
    end

    context "when the customers span several batches" do
      let(:batch_size) { 1 }
      let(:other_customer) { create(:customer, organization:, payment_provider: "stripe") }
      let(:connections) do
        [
          create(:stripe_customer, customer:, organization:, is_default: false),
          create(:stripe_customer, customer: other_customer, organization:, is_default: false),
          create(:anrok_customer, customer:, organization:, is_default: false),
          create(:anrok_customer, customer: other_customer, organization:, is_default: false)
        ]
      end

      before { connections }

      it "marks the connection of every customer default" do
        expect(result.summary[:payment_defaults_set]).to eq(2)
        expect(result.summary[:integration_defaults_set]).to eq(2)

        expect(connections.map { it.reload.is_default }).to all(be(true))
      end
    end

    context "when a customer has more connections than the batch size" do
      let(:customer) { create(:customer, organization:, payment_provider: nil) }
      let(:batch_size) { 1 }

      before do
        create(:stripe_customer, customer:, organization:, is_default: false)
        create(:gocardless_customer, customer:, organization:, is_default: false)
        create(:hubspot_customer, customer:, organization:, is_default: false)
        create(:salesforce_customer, customer:, organization:, is_default: false)
      end

      it "counts each of its conflicts once" do
        expect(result.summary[:payment_default_conflicts]).to eq(1)
        expect(result.summary[:integration_default_conflicts]).to eq(1)
      end
    end

    context "when the customer is discarded" do
      let(:discarded_customer) { create(:customer, organization:, payment_provider: "stripe", deleted_at: Time.current) }
      let(:pp_customer) { create(:stripe_customer, customer: discarded_customer, organization:, is_default: false) }

      before { pp_customer }

      it "marks its connection default" do
        expect(result.summary[:payment_defaults_set]).to eq(1)
        expect(pp_customer.reload.is_default).to be(true)
      end
    end

    context "with dry_run: true" do
      let(:dry_run) { true }
      let(:provider) { create(:stripe_provider, organization:, code: "stripe_eu") }
      let(:pp_customer) do
        # Simulate a legacy row: the model now derives code on save, so null it directly.
        create(:stripe_customer, customer:, organization:, payment_provider: provider).tap do |pp|
          pp.update_columns(code: nil, is_default: false) # rubocop:disable Rails/SkipsModelValidations
        end
      end

      before { pp_customer }

      it "reports what would change without persisting" do
        expect(result.summary[:payment_codes_set]).to eq(1)
        expect(result.summary[:payment_defaults_set]).to eq(1)

        pp_customer.reload
        expect(pp_customer.code).to be_nil
        expect(pp_customer.is_default).to be(false)
      end

      context "with an integration_customer missing its category" do
        let(:int_customer) do
          # Simulate a legacy row: the model now derives code/category on save, so null them directly.
          create(:netsuite_customer, customer:, organization:).tap do |ic|
            ic.update_columns(category: nil, is_default: false) # rubocop:disable Rails/SkipsModelValidations
          end
        end

        before { int_customer }

        it "counts the default it would set from the derived category" do
          expect(result.summary[:integration_categories_set]).to eq(1)
          expect(result.summary[:integration_defaults_set]).to eq(1)

          int_customer.reload
          expect(int_customer.category).to be_nil
          expect(int_customer.is_default).to be(false)
        end
      end
    end

    context "when a connection belongs to another organization" do
      let(:other_org) { create(:organization) }
      let(:other_customer) { create(:customer, organization: other_org, payment_provider: "stripe") }
      let(:provider) { create(:stripe_provider, organization: other_org, code: "stripe_other") }
      let(:integration) { create(:netsuite_integration, organization: other_org, code: "netsuite_other") }
      let(:pp_customer) { create(:stripe_customer, customer: other_customer, organization: other_org, payment_provider: provider, is_default: false) }
      let(:int_customer) { create(:netsuite_customer, customer: other_customer, organization: other_org, integration:, is_default: false) }

      before do
        # Simulate legacy rows: the model now derives code/category on save, so null them directly.
        pp_customer.update_columns(code: nil) # rubocop:disable Rails/SkipsModelValidations
        int_customer.update_columns(code: nil, category: nil) # rubocop:disable Rails/SkipsModelValidations
      end

      it "is not touched" do
        expect(result.summary.values).to all(be_zero)

        expect(pp_customer.reload).to have_attributes(code: nil, is_default: false)
        expect(int_customer.reload).to have_attributes(code: nil, category: nil, is_default: false)
      end
    end
  end
end
