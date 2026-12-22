# frozen_string_literal: true

require "rails_helper"

RSpec.describe Customer do
  subject(:customer) { create(:customer) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:billing_entity, refind: true) { create_default(:billing_entity, organization:) }

  it_behaves_like "paper_trail traceable"

  it { expect(described_class).to be_soft_deletable }

  it { is_expected.to belong_to(:applied_dunning_campaign).optional }
  it { is_expected.to belong_to(:billing_entity).optional }
  it { is_expected.to have_many(:daily_usages) }
  it { is_expected.to have_many(:billing_operations) }

  it { is_expected.to have_many(:integration_customers).dependent(:destroy) }
  it { is_expected.to have_many(:payment_methods) }
  it { is_expected.to have_many(:payment_requests) }
  it { is_expected.to have_many(:error_details).dependent(:destroy) }
  it { is_expected.to have_many(:order_forms) }
  it { is_expected.to have_many(:orders) }
  it { is_expected.to have_many(:catalog_wallets) }
  it { is_expected.to have_many(:usage_attribution_values) }

  it { is_expected.to have_one(:anrok_customer) }
  it { is_expected.to have_one(:fonoa_customer).order(%i[created_at id]) }
  it { is_expected.to have_one(:netsuite_customer).order(%i[created_at id]) }
  it { is_expected.to have_one(:xero_customer).order(%i[created_at id]) }
  it { is_expected.to have_one(:quickbooks_customer).order(%i[created_at id]) }
  it { is_expected.to have_one(:hubspot_customer).class_name("IntegrationCustomers::HubspotCustomer").order(%i[created_at id]) }
  it { is_expected.to have_one(:salesforce_customer).class_name("IntegrationCustomers::SalesforceCustomer").order(%i[created_at id]) }

  it { is_expected.to have_one(:default_payment_method) }
  it { is_expected.to have_one(:pending_vies_check) }

  it { is_expected.to have_many(:applied_invoice_custom_sections).class_name("Customer::AppliedInvoiceCustomSection").dependent(:destroy) }
  it { is_expected.to have_many(:selected_invoice_custom_sections).through(:applied_invoice_custom_sections).source(:invoice_custom_section) }
  it { is_expected.to have_many(:manual_selected_invoice_custom_sections).through(:applied_invoice_custom_sections).source(:invoice_custom_section).conditions(section_type: :manual) }
  it { is_expected.to have_many(:system_generated_invoice_custom_sections).through(:applied_invoice_custom_sections).source(:invoice_custom_section).conditions(section_type: :system_generated) }

  describe "enums" do
    it { is_expected.to define_enum_for(:account_type).with_values(described_class::ACCOUNT_TYPES).backed_by_column_of_type(:enum).with_suffix(:account).validating }
    it { is_expected.to define_enum_for(:finalize_zero_amount_invoice).with_values(inherit: 0, skip: 1, finalize: 2).with_prefix }
    it { is_expected.to define_enum_for(:customer_type).with_values(company: "company", individual: "individual").backed_by_column_of_type(:enum).with_prefix.validating(allowing_nil: true) }
  end

  describe "Clickhouse associations", clickhouse: true do
    it { is_expected.to have_many(:activity_logs).class_name("Clickhouse::ActivityLog") }
  end

  it "sets the default value to inherit" do
    expect(customer.finalize_zero_amount_invoice).to eq "inherit"
  end

  describe "normalizations" do
    it "strips null bytes from address and shipping address attributes" do
      normalized_customer = build(
        :customer,
        address_line1: "Foo\u0000Bar",
        address_line2: "Bar\u0000Baz",
        city: "Baz\u0000Qux",
        zipcode: "Qux\u0000Quux",
        state: "Quux\u0000Quuux",
        country: "Quuux\u0000Quuuux",
        shipping_address_line1: "Baz\u0000Qux",
        shipping_address_line2: "Qux\u0000Quux",
        shipping_city: "Quux\u0000Quuux",
        shipping_zipcode: "Quuux\u0000Quuuux",
        shipping_state: "Quuuux\u0000Quuuuux",
        shipping_country: "Quuuuux\u0000Quuuuuux"
      )

      expect(normalized_customer.address_line1).to eq("FooBar")
      expect(normalized_customer.address_line2).to eq("BarBaz")
      expect(normalized_customer.city).to eq("BazQux")
      expect(normalized_customer.zipcode).to eq("QuxQuux")
      expect(normalized_customer.state).to eq("QuuxQuuux")
      expect(normalized_customer.country).to eq("QuuuxQuuuux")
      expect(normalized_customer.shipping_address_line1).to eq("BazQux")
      expect(normalized_customer.shipping_address_line2).to eq("QuxQuux")
      expect(normalized_customer.shipping_city).to eq("QuuxQuuux")
      expect(normalized_customer.shipping_zipcode).to eq("QuuuxQuuuux")
      expect(normalized_customer.shipping_state).to eq("QuuuuxQuuuuux")
      expect(normalized_customer.shipping_country).to eq("QuuuuuxQuuuuuux")
    end

    it "return nil for empty strings" do
      described_class::ADDRESS_FIELDS.each do |field|
        expect(described_class.normalize_value_for(field, "")).to be_nil
      end
    end

    it "strips null bytes from identity and free-text attributes" do
      normalized_customer = build(
        :customer,
        name: "Foo\u0000Bar",
        firstname: "Jo\u0000hn",
        lastname: "Do\u0000e",
        legal_name: "Foo\u0000Corp",
        legal_number: "12\u000034",
        phone: "555\u00000199",
        url: "https://ex\u0000ample.test",
        logo_url: "https://ex\u0000ample.test/l.png",
        tax_identification_number: "FR\u000012345"
      )

      expect(normalized_customer.name).to eq("FooBar")
      expect(normalized_customer.firstname).to eq("John")
      expect(normalized_customer.lastname).to eq("Doe")
      expect(normalized_customer.legal_name).to eq("FooCorp")
      expect(normalized_customer.legal_number).to eq("1234")
      expect(normalized_customer.phone).to eq("5550199")
      expect(normalized_customer.url).to eq("https://example.test")
      expect(normalized_customer.logo_url).to eq("https://example.test/l.png")
      expect(normalized_customer.tax_identification_number).to eq("FR12345")
    end

    it "keeps empty identity values as empty strings (not nil)" do
      normalized_customer = build(:customer, firstname: "\u0000", lastname: "\u0000")

      expect(normalized_customer.firstname).to eq("")
      expect(normalized_customer.lastname).to eq("")
    end

    it "sanitizes the email" do
      normalized_customer = build(:customer, email: " john\u200B\u2013doe@example.com ")

      expect(normalized_customer.email).to eq("john-doe@example.com")
    end
  end

  describe "validations" do
    subject(:customer) do
      described_class.new(organization:, external_id:, billing_entity:)
    end

    let(:external_id) { SecureRandom.uuid }

    it "caps a changed net_payment_term at 365" do
      expect(customer).to allow_value(365).for(:net_payment_term)
      expect(customer).not_to allow_value(366).for(:net_payment_term)
    end

    it "keeps a net_payment_term stored above 365 valid while it is unchanged" do
      customer.net_payment_term = 400
      customer.clear_changes_information

      expect(customer).to be_valid
    end

    it "validates the language code" do
      customer.document_locale = nil
      expect(customer).to be_valid

      customer.document_locale = "en"
      expect(customer).to be_valid

      customer.document_locale = "foo"
      expect(customer).not_to be_valid

      customer.document_locale = ""
      expect(customer).not_to be_valid
    end

    it "validates the timezone" do
      expect(customer).to be_valid

      customer.timezone = "Europe/Paris"
      expect(customer).to be_valid

      customer.timezone = "foo"
      expect(customer).not_to be_valid

      customer.timezone = "America/Guadeloupe"
      expect(customer).not_to be_valid
    end

    it "validates the name length" do
      customer.name = "a" * 255
      expect(customer).to be_valid

      customer.name = "a" * 256
      expect(customer).not_to be_valid
    end

    it "does not validate the name length when the name is unchanged" do
      customer.save
      customer.update_column(:name, "a" * 256) # rubocop:disable Rails/SkipsModelValidations
      customer.timezone = "Europe/Paris"
      expect(customer).to be_valid
    end

    {
      name: 255, firstname: 255, lastname: 255, legal_name: 255, tax_identification_number: 255,
      address_line1: 500, address_line2: 500, zipcode: 255, city: 255, state: 255,
      shipping_address_line1: 500, shipping_address_line2: 500, shipping_zipcode: 255, shipping_city: 255,
      shipping_state: 255
    }.each do |field, max_length|
      describe "#{field} length validation" do
        it "accepts #{max_length} characters" do
          customer[field] = "a" * max_length
          expect(customer).to be_valid
        end

        it "rejects #{max_length + 1} characters with value_is_too_long" do
          customer[field] = "a" * (max_length + 1)

          expect(customer).not_to be_valid
          expect(customer.errors.where(field, :too_long)).to be_present
          expect(customer.errors.messages[field]).to eq(["value_is_too_long"])
        end

        context "when the stored value is already over #{max_length} characters" do
          before do
            customer.save!
            customer.update_column(field, "a" * (max_length + 1)) # rubocop:disable Rails/SkipsModelValidations
          end

          it "stays valid when another attribute changes" do
            customer.timezone = "Europe/Paris"
            expect(customer).to be_valid
          end
        end
      end
    end

    describe "of email" do
      let(:customer) { build_stubbed(:customer, email: "invalid @example.com") }
      let(:error) { customer.errors.where(:email, :invalid_email_format) }

      context "when email is not changed" do
        it "does not add an error" do
          customer.valid?
          expect(error).not_to be_present
        end
      end

      context "when email is changed" do
        before do
          customer.email = email
          customer.valid?
        end

        context "when there is only one email" do
          context "when email is nil" do
            let(:email) { nil }

            it "does not add an error" do
              expect(error).not_to be_present
            end
          end

          context "when email is empty string" do
            let(:email) { "" }

            it "does not add an error" do
              expect(error).not_to be_present
            end
          end

          context "when email is valid" do
            let(:email) { "test@test-test.com" }

            it "does not add an error" do
              expect(error).not_to be_present
            end
          end

          context "when email is invalid" do
            let(:email) { "test@test- test.com" }

            it "adds an error" do
              expect(error).to be_present
            end
          end
        end

        context "when there are multiple comma-separated emails" do
          context "when emails are valid" do
            let(:email) { "test@test-test.com, test2@test.com" }

            it "does not add an error" do
              expect(error).not_to be_present
            end
          end

          context "when emails are not valid" do
            context "when one of the emails is blank" do
              let(:email) { "test@test- test.com, test2@test.com," }

              it "adds an error" do
                expect(error).to be_present
              end
            end

            context "when first one is invalid" do
              let(:email) { "test@test- test.com, test2@test.com" }

              it "adds an error" do
                expect(error).to be_present
              end
            end

            context "when second one is invalid" do
              let(:email) { "test@test-test.com, test2@te st.com" }

              it "adds an error" do
                expect(error).to be_present
              end
            end

            context "when both are invalid" do
              let(:email) { "test@test -test.com, test2@te st.com" }

              it "adds an error" do
                expect(error).to be_present
              end
            end
          end
        end
      end
    end

    describe "of country" do
      let(:customer) { build_stubbed(:customer, country:) }
      let(:error) { customer.errors.where(:country, :country_code_invalid) }

      before { customer.valid? }

      context "with non-null country value" do
        context "when value is a valid country code" do
          let(:country) { TZInfo::Country.all_codes.sample }

          it "does not add an error" do
            expect(error).not_to be_present
          end
        end

        context "when value is an invalid country code" do
          let(:country) { "USA" }

          it "adds an error" do
            expect(error).to be_present
          end
        end
      end

      context "with null country value" do
        let(:country) { nil }

        it "does not add an error" do
          expect(error).not_to be_present
        end
      end
    end

    describe "of shipping country" do
      let(:customer) { build_stubbed(:customer, shipping_country:) }
      let(:error) { customer.errors.where(:shipping_country, :country_code_invalid) }

      before { customer.valid? }

      context "with non-null shipping country value" do
        context "when value is a valid country code" do
          let(:shipping_country) { TZInfo::Country.all_codes.sample }

          it "does not add an error" do
            expect(error).not_to be_present
          end
        end

        context "when value is an invalid country code" do
          let(:shipping_country) { "USA" }

          it "adds an error" do
            expect(error).to be_present
          end
        end
      end

      context "with null shipping country value" do
        let(:shipping_country) { nil }

        it "does not add an error" do
          expect(error).not_to be_present
        end
      end
    end

    it "validates subscription_invoice_issuing_date_anchor" do
      customer.subscription_invoice_issuing_date_anchor = nil
      expect(customer).to be_valid

      customer.subscription_invoice_issuing_date_anchor = "invalid"
      expect(customer).not_to be_valid

      customer.subscription_invoice_issuing_date_anchor = "current_period_end"
      expect(customer).to be_valid

      customer.subscription_invoice_issuing_date_anchor = "next_period_start"
      expect(customer).to be_valid
    end

    it "validates subscription_invoice_issuing_date_adjustments" do
      customer.subscription_invoice_issuing_date_adjustment = nil
      expect(customer).to be_valid

      customer.subscription_invoice_issuing_date_adjustment = "invalid"
      expect(customer).not_to be_valid

      customer.subscription_invoice_issuing_date_adjustment = "keep_anchor"
      expect(customer).to be_valid

      customer.subscription_invoice_issuing_date_adjustment = "align_with_finalization_date"
      expect(customer).to be_valid
    end

    it { is_expected.to validate_inclusion_of(:customer_type).in_array(described_class::CUSTOMER_TYPES.keys) }
    it { is_expected.to validate_inclusion_of(:payment_provider).in_array(%w[stripe gocardless cashfree adyen flutterwave moneyhash]).allow_nil }

    describe "x402_agent_address validation" do
      subject(:customer) { build(:customer, x402_agent_address:) }

      before { customer.valid? }

      context "with a lowercase EVM address" do
        let(:x402_agent_address) { "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed" }

        it "stores the checksummed address" do
          expect(customer.errors).to be_empty
          expect(customer.x402_agent_address).to eq("0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed")
        end
      end

      context "with a Solana address" do
        let(:x402_agent_address) { "2wKupLR9q6wXYppw8Gr2NvWxKBUqm4PPJKkQfoxHDBg4" }

        it "stores the address verbatim" do
          expect(customer.errors).to be_empty
          expect(customer.x402_agent_address).to eq("2wKupLR9q6wXYppw8Gr2NvWxKBUqm4PPJKkQfoxHDBg4")
        end
      end

      context "with a wrong EIP-55 checksum" do
        let(:x402_agent_address) { "0x5AAeb6053F3E94C9b9A09f33669435E7Ef1BeAed" }

        it { expect(customer.errors.messages[:x402_agent_address]).to eq(["invalid_format"]) }
      end

      context "with a malformed address" do
        let(:x402_agent_address) { "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beae" }

        it { expect(customer.errors.messages[:x402_agent_address]).to eq(["invalid_format"]) }
      end

      context "without an address" do
        let(:x402_agent_address) { nil }

        it { expect(customer.errors.messages[:x402_agent_address]).to be_empty }
      end
    end
  end

  describe "x402_agent_address after creation" do
    subject(:customer) { create(:customer, x402_agent_address: "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed") }

    it "refuses a new address" do
      expect { customer.x402_agent_address = "0xfB6916095ca1df60bB79Ce92cE3Ea74c37c5d359" }
        .to raise_error(ActiveRecord::ReadonlyAttributeError)
    end

    it "updates the other attributes" do
      expect(customer.update(name: "Agent")).to be(true)
    end
  end

  describe "x402_agent_address uniqueness" do
    subject(:duplicate) { build(:customer, organization:, x402_agent_address: address) }

    let(:address) { "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed" }
    let(:deleted_at) { nil }

    before { create(:customer, organization:, x402_agent_address: address, deleted_at:) }

    it "refuses a second customer of the organization" do
      expect { duplicate.save! }
        .to raise_error(ActiveRecord::RecordNotUnique, /index_customers_on_organization_id_and_x402_agent_address/)
    end

    context "when the first customer is deleted" do
      let(:deleted_at) { Time.current }

      it { expect(duplicate.save).to be(true) }
    end

    context "with another organization" do
      subject(:duplicate) { build(:customer, organization: create(:organization), x402_agent_address: address) }

      it { expect(duplicate.save).to be(true) }
    end
  end

  describe ".awaiting_wallet_refresh" do
    subject { described_class.awaiting_wallet_refresh }

    let!(:scoped) { create(:customer, awaiting_wallet_refresh: true) }

    before { create(:customer) }

    it "returns only customers awaiting wallet refresh" do
      expect(subject).to contain_exactly(scoped)
    end
  end

  describe ".with_active_wallets" do
    subject { described_class.with_active_wallets }

    let!(:scoped) { create(:wallet).customer }

    before do
      create(:customer)
      create(:wallet, :terminated)
    end

    it "returns customers that have at least one active wallet" do
      expect(subject).to contain_exactly(scoped)
    end
  end

  describe ".falling_back_to_default_dunning_campaign" do
    subject { described_class.falling_back_to_default_dunning_campaign }

    let!(:scoped) { create(:customer) }

    before do
      create(:customer, exclude_from_dunning_campaign: true)
      create(:customer, applied_dunning_campaign: create(:dunning_campaign))
    end

    it "returns customers that have no dunning campaign but should" do
      expect(subject).to contain_exactly(scoped)
    end
  end

  describe ".by_x402_agent_address" do
    subject(:customers) { described_class.by_x402_agent_address(address) }

    let!(:agent) { create(:customer, x402_agent_address: "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed") }

    before { create(:customer) }

    context "with a lowercase variant" do
      let(:address) { "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed" }

      it { expect(customers).to contain_exactly(agent) }
    end

    context "with a malformed address" do
      let(:address) { "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beae" }

      it { expect(customers).to be_empty }
    end

    context "without an address" do
      let(:address) { nil }

      it { expect(customers).to be_empty }
    end
  end

  describe "#display_name" do
    subject(:customer) { build_stubbed(:customer, name:, legal_name:, firstname:, lastname:) }

    let(:name) { "ACME Inc" }
    let(:legal_name) { "ACME International Corporation" }
    let(:firstname) { "Thomas" }
    let(:lastname) { "Anderson" }

    context "when all fields are nil" do
      let(:name) { nil }
      let(:legal_name) { nil }
      let(:firstname) { nil }
      let(:lastname) { nil }

      it "returns an empty string" do
        expect(customer.display_name).to eq("")
      end
    end

    context "when name and legal_name are nil" do
      let(:name) { nil }
      let(:legal_name) { nil }

      it "returns only firstname and lastname if present" do
        expect(customer.display_name).to eq("Thomas Anderson")
      end
    end

    context "when firstname and lastname are nil" do
      let(:firstname) { nil }
      let(:lastname) { nil }

      it "returns only the legal_name" do
        expect(customer.display_name).to eq("ACME International Corporation")
      end

      context "when we dont have a legal_name" do
        let(:legal_name) { nil }

        it "returns only the name if present" do
          expect(customer.display_name).to eq("ACME Inc")
        end
      end
    end

    context "when name is present and both firstname and lastname are present" do
      let(:legal_name) { nil }

      it "returns name with firstname and lastname" do
        expect(customer.display_name).to eq("ACME Inc - Thomas Anderson")
        expect(customer.display_name(prefer_legal_name: false)).to eq("ACME Inc - Thomas Anderson")
      end
    end

    context "when legal_name is present and both firstname and lastname are present" do
      let(:name) { nil }

      it "returns legal_name with firstname and lastname" do
        expect(customer.display_name).to eq("ACME International Corporation - Thomas Anderson")
        expect(customer.display_name(prefer_legal_name: false)).to eq("Thomas Anderson")
      end
    end

    context "when all fields are present" do
      it "returns display name" do
        expect(customer.display_name).to eq("ACME International Corporation - Thomas Anderson")
        expect(customer.display_name(prefer_legal_name: false)).to eq("ACME Inc - Thomas Anderson")
      end
    end
  end

  describe "customer_type enum" do
    subject(:customer) { build_stubbed(:customer, customer_type:) }

    context "when customer_type is company" do
      let(:customer_type) { "company" }

      it "identifies the customer as a company" do
        expect(customer.customer_type).to eq("company")
        expect(customer.customer_type_company?).to be true
      end
    end

    context "when customer_type is individual" do
      let(:customer_type) { "individual" }

      it "identifies the customer as an individual" do
        expect(customer.customer_type).to eq("individual")
        expect(customer.customer_type_individual?).to be true
      end
    end

    context "when customer_type is nil" do
      subject(:customer) { build(:customer) }

      it "defaults to nil for existing customers" do
        expect(customer.customer_type).to be_nil
      end
    end
  end

  describe "account_type enum" do
    subject(:customer) { build_stubbed(:customer, account_type:) }

    context "when account_type is customer" do
      let(:account_type) { "customer" }

      it "identifies the customer as a customer" do
        expect(customer.account_type).to eq("customer")
        expect(customer).to be_customer_account
      end
    end

    context "when account_type is partner" do
      let(:account_type) { "partner" }

      it "identifies the customer as partner" do
        expect(customer.account_type).to eq("partner")
        expect(customer).to be_partner_account
      end
    end

    context "when account_type is nil" do
      subject(:customer) { build(:customer) }

      it "defaults to customer for existing customers" do
        expect(customer.account_type).to eq "customer"
      end
    end
  end

  describe "preferred_document_locale" do
    subject(:preferred_document_locale) { customer.preferred_document_locale }

    let(:customer) do
      described_class.new(
        organization:,
        billing_entity:,
        document_locale: "en"
      )
    end

    it "returns the customer document_locale" do
      expect(preferred_document_locale).to eq(:en)
    end

    context "when customer does not have a document_locale" do
      before do
        customer.document_locale = nil
        billing_entity.document_locale = "fr"
      end

      it "returns the billing_entity document_locale" do
        expect(customer.preferred_document_locale).to eq(:fr)
      end
    end
  end

  describe "#editable?" do
    subject(:editable) { customer.editable? }

    context "when customer has a wallet" do
      let(:customer) { wallet.customer }
      let(:wallet) { create(:wallet) }

      it "returns false" do
        expect(editable).to eq(false)
      end
    end

    context "when customer has a coupon applied" do
      let(:customer) { applied_coupon.customer }
      let(:applied_coupon) { create(:applied_coupon) }

      it "returns false" do
        expect(editable).to eq(false)
      end
    end

    context "when customer has an addon applied" do
      let(:customer) { applied_add_on.customer }
      let(:applied_add_on) { create(:applied_add_on) }

      it "returns false" do
        expect(editable).to eq(false)
      end
    end

    context "when customer has an invoice" do
      let(:customer) { invoice.customer }
      let(:invoice) { create(:invoice) }

      it "returns false" do
        expect(editable).to eq(false)
      end
    end

    context "when customer has a subscription" do
      let(:customer) { subscription.customer }
      let(:subscription) { create(:subscription) }

      it "returns false" do
        expect(editable).to eq(false)
      end
    end

    context "when customer has no record that prevents editing" do
      it "returns true" do
        expect(editable).to eq(true)
      end
    end
  end

  describe "#vies_check_in_progress?" do
    subject(:vies_check_in_progress) { customer.vies_check_in_progress? }

    context "when billing entity does not have eu_tax_management enabled" do
      before { customer.billing_entity.update!(eu_tax_management: false) }

      it "returns false" do
        expect(vies_check_in_progress).to eq(false)
      end
    end

    context "when billing entity has eu_tax_management enabled" do
      before { customer.billing_entity.update!(eu_tax_management: true) }

      context "when customer has no pending_vies_check" do
        it "returns false" do
          expect(vies_check_in_progress).to eq(false)
        end
      end

      context "when customer has a pending_vies_check" do
        before { create(:pending_vies_check, customer:) }

        it "returns true" do
          expect(vies_check_in_progress).to eq(true)
        end
      end
    end
  end

  describe "#provider_customer" do
    subject(:customer) { create(:customer, organization:, payment_provider:) }

    context "when payment provider is stripe" do
      let(:payment_provider) { "stripe" }
      let(:stripe_customer) { create(:stripe_customer, customer:) }

      before { stripe_customer }

      it "returns the stripe provider customer object" do
        expect(customer.provider_customer).to eq(stripe_customer)
      end
    end

    context "when payment provider is gocardless" do
      let(:payment_provider) { "gocardless" }
      let(:gocardless_customer) { create(:gocardless_customer, customer:) }

      before { gocardless_customer }

      it "returns the gocardless provider customer object" do
        expect(customer.provider_customer).to eq(gocardless_customer)
      end
    end
  end

  describe "#payment_connection_status" do
    subject { customer.payment_connection_status }

    let(:customer) { create(:customer, organization:) }

    context "when the customer has no payment connection" do
      it { is_expected.to eq("not_connected") }
    end

    context "when no payment connection is default" do
      before { create(:stripe_customer, customer:, is_default: false) }

      it { is_expected.to eq("not_connected") }
    end

    context "when a provider connection is default" do
      before { create(:stripe_customer, customer:, is_default: true) }

      it { is_expected.to eq("connected") }
    end

    context "when the manual connection is default" do
      before { create(:manual_payment_provider_customer, customer:, is_default: true) }

      it { is_expected.to eq("manual") }
    end
  end

  describe "#applicable_timezone" do
    subject(:customer) do
      described_class.new(billing_entity:, timezone: "Europe/Paris")
    end

    it "returns the customer timezone" do
      expect(customer.applicable_timezone).to eq("Europe/Paris")
    end

    context "when customer does not have a timezone" do
      let(:billing_entity_timezone) { "Europe/London" }

      before do
        customer.timezone = nil
        billing_entity.timezone = billing_entity_timezone
      end

      it "returns the billing entity timezone" do
        expect(customer.applicable_timezone).to eq("Europe/London")
      end

      context "when billing entity timezone is nil" do
        let(:billing_entity_timezone) { nil }

        it "returns the default timezone" do
          expect(customer.applicable_timezone).to eq("UTC")
        end
      end
    end
  end

  describe "#applicable_invoice_grace_period" do
    subject(:customer) do
      described_class.new(billing_entity:, invoice_grace_period: 3)
    end

    it "returns the customer invoice_grace_period" do
      expect(customer.applicable_invoice_grace_period).to eq(3)
    end

    context "when another billing entity is provided" do
      let(:other_billing_entity) { build(:billing_entity, invoice_grace_period: 7) }

      it "keeps the customer invoice_grace_period" do
        expect(customer.applicable_invoice_grace_period(billing_entity: other_billing_entity)).to eq(3)
      end
    end

    context "when customer does not have an invoice grace period" do
      let(:billing_entity_invoice_grace_period) { 5 }

      before do
        customer.invoice_grace_period = nil
        billing_entity.invoice_grace_period = billing_entity_invoice_grace_period
      end

      it "returns the billing entity invoice_grace_period" do
        expect(customer.applicable_invoice_grace_period).to eq(5)
      end

      context "when another billing entity is provided" do
        let(:other_billing_entity) { build(:billing_entity, invoice_grace_period: 7) }

        it "returns the provided billing entity invoice_grace_period" do
          expect(customer.applicable_invoice_grace_period(billing_entity: other_billing_entity)).to eq(7)
        end
      end

      context "when billing entity invoice_grace_period is nil" do
        let(:billing_entity_invoice_grace_period) { nil }

        it "returns the default invoice_grace_period" do
          expect(customer.applicable_invoice_grace_period).to eq(0)
        end
      end
    end
  end

  describe "#applicable_subscription_invoice_issuing_date_anchor" do
    subject(:customer) do
      described_class.new(billing_entity:, subscription_invoice_issuing_date_anchor:)
    end

    context "when customer has subscription_invoice_issuing_date_anchor" do
      let(:subscription_invoice_issuing_date_anchor) { "current_period_end" }

      it "returns the customer subscription_invoice_issuing_date_anchor" do
        expect(customer.applicable_subscription_invoice_issuing_date_anchor).to eq("current_period_end")
      end
    end

    context "when customer does not have subscription_invoice_issuing_date_anchor" do
      let(:subscription_invoice_issuing_date_anchor) { nil }

      it "returns the billing entity subscription_invoice_issuing_date_anchor" do
        expect(customer.applicable_subscription_invoice_issuing_date_anchor).to eq("next_period_start")
      end
    end
  end

  describe "#applicable_subscription_invoice_issuing_date_adjustment" do
    subject(:customer) do
      described_class.new(billing_entity:, subscription_invoice_issuing_date_adjustment:)
    end

    context "when customer has subscription_invoice_issuing_date_adjustment" do
      let(:subscription_invoice_issuing_date_adjustment) { "keep_anchor" }

      it "returns the customer subscription_invoice_issuing_date_adjustment" do
        expect(customer.applicable_subscription_invoice_issuing_date_adjustment).to eq("keep_anchor")
      end
    end

    context "when customer does not have subscription_invoice_issuing_date_adjustment" do
      let(:subscription_invoice_issuing_date_adjustment) { nil }

      it "returns the billing entity subscription_invoice_issuing_date_adjustment" do
        expect(customer.applicable_subscription_invoice_issuing_date_adjustment).to eq("align_with_finalization_date")
      end
    end
  end

  describe "#applicable_net_payment_term" do
    subject(:applicable_net_payment_term) { customer.applicable_net_payment_term }

    let(:customer) do
      described_class.new(organization:, billing_entity:, net_payment_term: 15)
    end

    it "returns the customer net_payment_term" do
      expect(applicable_net_payment_term).to eq(15)
    end

    context "when customer does not have a net payment term" do
      let(:billing_entity_net_payment_term) { 30 }

      before do
        customer.net_payment_term = nil
        billing_entity.net_payment_term = billing_entity_net_payment_term
      end

      it "returns the billing entity net payment term" do
        expect(applicable_net_payment_term).to eq(billing_entity_net_payment_term)
      end

      context "when billing entity net_payment_term is nil" do
        let(:billing_entity_net_payment_term) { nil }

        it { is_expected.to be_nil }
      end
    end
  end

  describe "scoped selected_invoice_custom_sections" do
    let(:organization) { customer.organization }
    let(:manual_section) { create(:invoice_custom_section, organization:, section_type: :manual) }
    let(:system_generated_section) { create(:invoice_custom_section, organization:, section_type: :system_generated) }
    let(:customer_applied_manual_section) { create(:customer_applied_invoice_custom_section, customer:, invoice_custom_section: manual_section) }
    let(:customer_applied_system_generated_section) { create(:customer_applied_invoice_custom_section, customer:, invoice_custom_section: system_generated_section) }

    before do
      customer_applied_manual_section
      customer_applied_system_generated_section
    end

    it "returns the correct sections for each scoped association" do
      expect(customer.manual_selected_invoice_custom_sections).to contain_exactly(manual_section)
      expect(customer.system_generated_invoice_custom_sections).to contain_exactly(system_generated_section)
    end
  end

  describe "#applicable_invoice_custom_sections" do
    let(:organization) { customer.organization }
    let(:billing_entity) { customer.billing_entity }

    let(:manual_customer_section) do
      create(:invoice_custom_section, organization:, section_type: :manual, name: "Customer Section")
    end

    let(:manual_billing_entity_section) do
      create(:invoice_custom_section, organization:, section_type: :manual, name: "Billing Entity Section")
    end

    let(:system_generated_section) do
      create(:invoice_custom_section, organization:, section_type: :system_generated, name: "System Section")
    end

    context "when skip_invoice_custom_sections is true and there are system sections" do
      before do
        customer.update!(skip_invoice_custom_sections: true)
        create(:customer_applied_invoice_custom_section, customer:, organization:, billing_entity:, invoice_custom_section: system_generated_section)
      end

      it "returns only system generated sections" do
        expect(customer.applicable_invoice_custom_sections).to contain_exactly(system_generated_section)
      end
    end

    context "when customer has manual and system sections" do
      before do
        create(:customer_applied_invoice_custom_section, customer:, organization:, billing_entity:, invoice_custom_section: manual_customer_section)
        create(:customer_applied_invoice_custom_section, customer:, organization:, billing_entity:, invoice_custom_section: system_generated_section)
      end

      it "returns both manual and system generated sections" do
        expect(customer.applicable_invoice_custom_sections).to contain_exactly(manual_customer_section, system_generated_section)
      end
    end

    context "when customer has no manual, but billing entity has manual, and customer has system" do
      before do
        create(:billing_entity_applied_invoice_custom_section, organization:, billing_entity:, invoice_custom_section: manual_billing_entity_section)
        create(:customer_applied_invoice_custom_section, customer:, organization:, billing_entity:, invoice_custom_section: system_generated_section)
      end

      it "returns billing entity manual + system sections" do
        expect(customer.applicable_invoice_custom_sections).to contain_exactly(manual_billing_entity_section, system_generated_section)
      end
    end

    context "when only billing entity has manual sections and no system sections" do
      before do
        create(:billing_entity_applied_invoice_custom_section, organization:, billing_entity:, invoice_custom_section: manual_billing_entity_section)
      end

      it "returns only billing entity manual sections" do
        expect(customer.applicable_invoice_custom_sections).to contain_exactly(manual_billing_entity_section)
      end
    end

    context "when only system_generated sections exist" do
      before do
        create(:customer_applied_invoice_custom_section, customer:, organization:, billing_entity:, invoice_custom_section: system_generated_section)
      end

      it "returns only system_generated sections" do
        expect(customer.applicable_invoice_custom_sections).to contain_exactly(system_generated_section)
      end
    end

    context "when no manual or system_generated sections are selected" do
      it "returns an empty collection" do
        expect(customer.applicable_invoice_custom_sections).to be_empty
      end
    end
  end

  describe "#configurable_invoice_custom_sections" do
    let(:organization) { customer.organization }
    let(:billing_entity) { customer.billing_entity }
    let(:invoice_custom_section_a) { create(:invoice_custom_section, organization:) }
    let(:invoice_custom_section_b) { create(:invoice_custom_section, organization:) }

    before do
      invoice_custom_section_a
      invoice_custom_section_b
    end

    context "when customer has skip_invoice_custom_sections set to true" do
      before do
        customer.update!(skip_invoice_custom_sections: true)
        create(:billing_entity_applied_invoice_custom_section, billing_entity:, invoice_custom_section: invoice_custom_section_a)
      end

      it "returns an empty collection" do
        expect(customer.configurable_invoice_custom_sections).to be_empty
      end
    end

    context "when customer has its own applied_invoice_custom_sections" do
      before do
        create(:customer_applied_invoice_custom_section, customer:, invoice_custom_section: invoice_custom_section_b)
      end

      it "returns the customer's selected_invoice_custom_sections" do
        expect(customer.configurable_invoice_custom_sections).to contain_exactly(invoice_custom_section_b)
      end
    end

    context "when customer does not have any applied_invoice_custom_sections but billing entity has" do
      before do
        create(:billing_entity_applied_invoice_custom_section, billing_entity:, invoice_custom_section: invoice_custom_section_a)
      end

      it "returns the billing entity's invoice_custom_sections" do
        expect(customer.configurable_invoice_custom_sections).to contain_exactly(invoice_custom_section_a)
      end
    end

    context "when neither customer nor billing entity have selected invoice custom sections" do
      it "returns an empty collection" do
        expect(customer.configurable_invoice_custom_sections).to be_empty
      end
    end
  end

  describe "timezones" do
    subject(:customer) do
      build(
        :customer,
        organization:,
        timezone: "Europe/Paris",
        created_at: DateTime.parse("2022-11-17 23:34:23")
      )
    end

    let(:organization) { create(:organization) }

    before do
      organization.default_billing_entity.update(timezone: "America/Los_Angeles")
    end

    it "has helper to get dates in timezones" do
      expect(customer.created_at.to_s).to eq("2022-11-17 23:34:23 UTC")
      expect(customer.created_at_in_customer_timezone.to_s).to eq("2022-11-18 00:34:23 +0100")
      expect(customer.created_at_in_organization_timezone.to_s).to eq("2022-11-17 15:34:23 -0800")
      expect(customer.created_at_in_billing_entity_timezone.to_s).to eq("2022-11-17 15:34:23 -0800")
    end
  end

  describe "slug" do
    let(:organization) { create(:organization, name: "LAGO") }

    let(:customer) do
      build(:customer, organization:)
    end

    it "assigns a sequential id and a slug to a new customer" do
      customer.save
      organization_id_substring = organization.id.last(4).upcase

      expect(customer).to be_valid
      expect(customer.sequential_id).to eq(1)
      expect(customer.slug).to eq("LAG-#{organization_id_substring}-001")
    end

    context "with custom document_number_prefix" do
      let(:organization) { create(:organization, name: "LAGO") }

      before do
        create(:customer, organization:, sequential_id: 5)
        organization.update!(document_number_prefix: "ORG-55")
      end

      it "assigns a sequential id and a slug to a new customer" do
        customer.save

        expect(customer).to be_valid
        expect(customer.sequential_id).to eq(6)
        expect(customer.slug).to eq("ORG-55-006")
      end
    end

    context "with a discarded customer" do
      before { create(:customer, organization:, sequential_id: 5, deleted_at: Time.current) }

      it "counts the discarded customer in the sequence" do
        customer.save
        organization_id_substring = organization.id.last(4).upcase

        expect(customer.sequential_id).to eq(6)
        expect(customer.slug).to eq("LAG-#{organization_id_substring}-006")
      end
    end
  end

  describe "#same_billing_and_shipping_address?" do
    subject(:method_call) { customer.same_billing_and_shipping_address? }

    context "when shipping address is present" do
      context "when shipping address is not the same as billing address" do
        let(:customer) { build_stubbed(:customer, :with_shipping_address) }

        it "returns false" do
          expect(subject).to be(false)
        end
      end

      context "when shipping address is the same as billing address" do
        let(:customer) { build_stubbed(:customer, :with_same_billing_and_shipping_address) }

        it "returns true" do
          expect(subject).to be(true)
        end
      end
    end

    context "when shipping address is not present" do
      let(:customer) { build_stubbed(:customer) }

      it "returns true" do
        expect(subject).to be(true)
      end
    end
  end

  describe "#empty_billing_and_shipping_address?" do
    subject(:method_call) { customer.empty_billing_and_shipping_address? }

    context "when shipping address is present" do
      context "when billing address is present" do
        let(:customer) { build_stubbed(:customer, :with_shipping_address) }

        it "returns false" do
          expect(subject).to be(false)
        end
      end

      context "when billing address is not present" do
        let(:customer) do
          build_stubbed(
            :customer,
            :with_shipping_address,
            address_line1: nil,
            address_line2: nil,
            city: nil,
            zipcode: nil,
            state: nil,
            country: nil
          )
        end

        it "returns false" do
          expect(subject).to be(false)
        end
      end
    end

    context "when shipping address is not present" do
      context "when billing address is present" do
        let(:customer) { build_stubbed(:customer) }

        it "returns false" do
          expect(subject).to be(false)
        end
      end

      context "when billing address is not present" do
        let(:customer) do
          build_stubbed(
            :customer,
            address_line1: nil,
            address_line2: nil,
            city: nil,
            zipcode: nil,
            state: nil,
            country: nil
          )
        end

        it "returns true" do
          expect(subject).to be(true)
        end
      end
    end
  end

  describe "#effective_shipping_address" do
    subject(:effective_shipping_address) { customer.effective_shipping_address }

    let(:billing) do
      {
        address_line1: "Billing 1",
        address_line2: "Billing 2",
        city: "Billing City",
        zipcode: "11111",
        state: "Billing State",
        country: "FR"
      }
    end

    context "when shipping fields are all populated" do
      let(:customer) { build_stubbed(:customer, :with_shipping_address, **billing) }

      it "returns shipping values" do
        expect(subject).to eq(
          address_line1: customer.shipping_address_line1,
          address_line2: customer.shipping_address_line2,
          city: customer.shipping_city,
          zipcode: customer.shipping_zipcode,
          state: customer.shipping_state,
          country: customer.shipping_country
        )
      end
    end

    context "when shipping fields are all nil" do
      let(:customer) { build_stubbed(:customer, **billing) }

      it "falls back to billing values for every field" do
        expect(subject).to eq(billing)
      end
    end

    context "when shipping fields are blank strings" do
      let(:customer) do
        build_stubbed(
          :customer,
          **billing,
          shipping_address_line1: "",
          shipping_address_line2: "",
          shipping_city: "",
          shipping_zipcode: "",
          shipping_state: "",
          shipping_country: ""
        )
      end

      it "falls back to billing values for every field" do
        expect(subject).to eq(billing)
      end
    end

    context "when only some shipping fields are present" do
      let(:customer) do
        build_stubbed(
          :customer,
          **billing,
          shipping_address_line1: "Shipping 1",
          shipping_city: "Shipping City"
        )
      end

      it "falls back per-field" do
        expect(subject).to eq(
          address_line1: "Shipping 1",
          address_line2: "Billing 2",
          city: "Shipping City",
          zipcode: "11111",
          state: "Billing State",
          country: "FR"
        )
      end
    end
  end

  describe "#overdue_balance_cents" do
    subject(:overdue_balance_cents) { customer.overdue_balance_cents }

    let_it_be(:customer) { create(:customer, currency: "USD") }

    context "when there are no overdue invoices" do
      before do
        create(:invoice, customer: customer, payment_overdue: false, currency: "USD", total_amount_cents: 5_00)
      end

      it { is_expected.to be_zero }
    end

    context "when there are overdue invoices in the customer's currency" do
      before do
        create(:invoice, customer: customer, payment_overdue: true, currency: "USD", total_amount_cents: 2_00)
        create(:invoice, customer: customer, payment_overdue: true, currency: "USD", total_amount_cents: 3_00)
      end

      it { is_expected.to eq 5_00 }
    end

    context "when there are overdue invoices in a different currency" do
      before do
        create(:invoice, customer: customer, payment_overdue: true, currency: "USD", total_amount_cents: 4_00)
        create(:invoice, customer: customer, payment_overdue: true, currency: "EUR", total_amount_cents: 3_00)
      end

      it "ignores invoices in other currencies" do
        expect(customer.overdue_balance_cents).to eq 4_00
      end
    end

    context "when there are both overdue and non-overdue invoices" do
      before do
        create(:invoice, customer: customer, payment_overdue: true, currency: "USD", total_amount_cents: 2_00)
        create(:invoice, customer: customer, payment_overdue: false, currency: "USD", total_amount_cents: 1_00)
      end

      it "only sums the overdue invoices" do
        expect(customer.overdue_balance_cents).to eq 2_00
      end
    end

    context "when invoices are self billed" do
      before do
        create(:invoice, customer: customer, payment_overdue: true, currency: "USD", total_amount_cents: 2_00)
        create(:invoice, :self_billed, customer: customer, payment_overdue: true, currency: "USD", total_amount_cents: 3_00)
      end

      it "ignores self billed invoices" do
        expect(customer.overdue_balance_cents).to eq 2_00
      end
    end

    context "when an explicit currency parameter is provided" do
      before do
        create(:invoice, customer: customer, payment_overdue: true, currency: "USD", total_amount_cents: 4_00)
        create(:invoice, customer: customer, payment_overdue: true, currency: "EUR", total_amount_cents: 7_00)
      end

      it "returns overdue balance for the specified currency" do
        expect(customer.overdue_balance_cents("EUR")).to eq 7_00
        expect(customer.overdue_balance_cents("USD")).to eq 4_00
      end
    end
  end

  describe "#overdue_balances" do
    let_it_be(:customer) { create(:customer, currency: "USD") }

    context "when there are no overdue invoices" do
      it "returns an empty hash" do
        expect(customer.overdue_balances).to eq({})
      end
    end

    context "when there are overdue invoices in multiple currencies" do
      before do
        create(:invoice, customer: customer, payment_overdue: true, currency: "USD", total_amount_cents: 2_00)
        create(:invoice, customer: customer, payment_overdue: true, currency: "USD", total_amount_cents: 3_00)
        create(:invoice, customer: customer, payment_overdue: true, currency: "EUR", total_amount_cents: 10_00)
      end

      it "returns per-currency breakdown" do
        expect(customer.overdue_balances).to eq("USD" => 5_00, "EUR" => 10_00)
      end
    end

    context "when customer have paid and overdue invoices" do
      before do
        create(:invoice, customer: customer, payment_overdue: true, currency: "USD", total_amount_cents: 2_00)
        create(:invoice, customer: customer, payment_overdue: false, currency: "USD", total_amount_cents: 5_00)
        create(:invoice, customer: customer, payment_overdue: false, currency: "EUR", total_amount_cents: 8_00)
      end

      it "only includes overdue invoices" do
        expect(customer.overdue_balances).to eq("USD" => 2_00)
      end
    end

    context "when invoices are self billed" do
      before do
        create(:invoice, customer: customer, payment_overdue: true, currency: "USD", total_amount_cents: 2_00)
        create(:invoice, :self_billed, customer: customer, payment_overdue: true, currency: "USD", total_amount_cents: 3_00)
      end

      it "ignores self billed invoices" do
        expect(customer.overdue_balances).to eq("USD" => 2_00)
      end
    end
  end

  describe "#reset_dunning_campaign!" do
    let(:customer) do
      create(
        :customer,
        last_dunning_campaign_attempt: 5,
        last_dunning_campaign_attempt_at: 1.day.ago,
        dunning_currency_attempts: {"EUR" => 3, "USD" => 2}
      )
    end

    it "changes dunning campaign status counters" do
      expect { customer.reset_dunning_campaign! && customer.reload }
        .to change(customer, :last_dunning_campaign_attempt).to(0)
        .and change(customer, :last_dunning_campaign_attempt_at).to(nil)
        .and change(customer, :dunning_currency_attempts).to({})
    end
  end

  describe "#reset_dunning_campaign_for_currency!" do
    let_it_be(:last_dunning_campaign_attempt_at) { 1.day.ago }
    let_it_be(:customer, refind: true) do
      create(
        :customer,
        last_dunning_campaign_attempt: 5,
        last_dunning_campaign_attempt_at:,
        dunning_currency_attempts: {"EUR" => 3, "USD" => 2}
      )
    end

    it "resets only the specified currency to zero and keeps others" do
      expect { customer.reset_dunning_campaign_for_currency!("EUR") && customer.reload }
        .to change(customer, :dunning_currency_attempts).to({"EUR" => 0, "USD" => 2})
        .and change(customer, :last_dunning_campaign_attempt).to(0)
    end

    it "preserves last_dunning_campaign_attempt_at when other currencies are active" do
      customer.reset_dunning_campaign_for_currency!("EUR")
      customer.reload
      expect(customer.last_dunning_campaign_attempt_at).to be_within(1.second).of(last_dunning_campaign_attempt_at)
    end

    context "when all currencies are reset to zero" do
      let(:customer) do
        create(
          :customer,
          last_dunning_campaign_attempt: 5,
          last_dunning_campaign_attempt_at:,
          dunning_currency_attempts: {"EUR" => 3}
        )
      end

      it "clears the timestamp so dunning can restart immediately" do
        expect { customer.reset_dunning_campaign_for_currency!("EUR") && customer.reload }
          .to change(customer, :dunning_currency_attempts).to({"EUR" => 0})
          .and change(customer, :last_dunning_campaign_attempt_at).to(nil)
      end
    end
  end

  describe "#flag_wallets_for_refresh" do
    subject { customer.flag_wallets_for_refresh }

    let(:customer) { create(:customer, awaiting_wallet_refresh:) }

    context "when customer has at least one active wallet" do
      before { create(:wallet, customer:) }

      context "when customer already awaiting wallet refresh" do
        let(:awaiting_wallet_refresh) { true }

        it "keeps customer as awaiting wallet refresh" do
          expect { subject }.not_to change(customer, :awaiting_wallet_refresh).from(true)
        end
      end

      context "when customer is not awaiting wallet refresh" do
        let(:awaiting_wallet_refresh) { false }

        it "marks customer as awaiting wallet refresh" do
          expect { subject }.to change(customer, :awaiting_wallet_refresh).from(false).to(true)
        end
      end
    end

    context "when customer has no wallet" do
      context "when customer already awaiting wallet refresh" do
        let(:awaiting_wallet_refresh) { true }

        it "does not change customer" do
          expect { subject }.not_to change(customer, :awaiting_wallet_refresh)
        end
      end

      context "when customer is not awaiting wallet refresh" do
        let(:awaiting_wallet_refresh) { false }

        it "does not change customer" do
          expect { subject }.not_to change(customer, :awaiting_wallet_refresh)
        end
      end
    end
  end

  describe "#legacy_tax_customer" do
    let(:customer) { create(:customer) }

    context "with anrok attached" do
      let(:anrok_customer) { create(:anrok_customer, customer:) }

      before { anrok_customer }

      it "returns anrok customer" do
        expect(customer.legacy_tax_customer).to eq(anrok_customer)
      end
    end

    context "with avalara attached" do
      let(:avalara_customer) { create(:avalara_customer, customer:) }

      before { avalara_customer }

      it "returns avalara customer" do
        expect(customer.legacy_tax_customer).to eq(avalara_customer)
      end
    end

    context "with fonoa attached" do
      let(:fonoa_customer) { create(:fonoa_customer, customer:) }

      before { fonoa_customer }

      it "returns fonoa customer" do
        expect(customer.tax_customer).to eq(fonoa_customer)
      end
    end

    context "without any tax integration" do
      it "returns nil" do
        expect(customer.legacy_tax_customer).to eq(nil)
      end
    end

    context "when the tax integration is not the default" do
      let(:customer) { create(:customer, organization: create(:organization, feature_flags: ["multi_connection"])) }
      let(:anrok_customer) { create(:anrok_customer, customer:, is_default: false) }

      before { anrok_customer }

      it "returns it, whatever multi_connection" do
        expect(customer.legacy_tax_customer).to eq(anrok_customer)
      end
    end
  end

  describe "#payment_connection" do
    let_it_be(:customer) { create(:customer) }
    let!(:default_connection) { create(:stripe_customer, customer:, code: "stripe_eu", is_default: true) }
    let!(:other_connection) { create(:gocardless_customer, customer:, code: "gc") }

    it "returns the default connection when no code is given" do
      expect(customer.payment_connection).to eq(default_connection)
    end

    it "returns the connection matching the given code" do
      expect(customer.payment_connection("gc")).to eq(other_connection)
    end

    it "returns nil for an unknown code" do
      expect(customer.payment_connection("unknown")).to be_nil
    end
  end

  describe "#legacy_accounting_customer" do
    subject(:method_call) { customer.legacy_accounting_customer }

    let(:customer) { create(:customer, organization:) }
    let(:link_ids) { [SecureRandom.uuid, SecureRandom.uuid].sort }
    let(:xero_customer) { create(:xero_customer, id: link_ids.first, customer:, is_default: false) }
    let(:netsuite_customer) { create(:netsuite_customer, id: link_ids.last, customer:, created_at: 2.days.ago) }

    before do
      create(:hubspot_customer, customer:)
      xero_customer
      netsuite_customer
    end

    # The ids run against the creation order: the oldest link wins, so adding a link never moves the syncs.
    it "returns the oldest accounting connection" do
      expect(method_call).to eq(netsuite_customer)
    end
  end

  describe "#legacy_payment_provider" do
    subject(:method_call) { customer.legacy_payment_provider }

    let(:customer) { create(:customer, payment_provider: "stripe", payment_provider_code: "stripe_us") }
    let(:stripe_us) { create(:stripe_provider, code: "stripe_us") }

    before do
      stripe_us
      create(:stripe_provider, code: "stripe_eu")
    end

    it "returns the provider named by the payment provider type and code" do
      expect(method_call).to eq(stripe_us)
    end

    context "when no provider has that code" do
      let(:customer) { create(:customer, payment_provider: "stripe", payment_provider_code: "unknown") }

      it "returns nil" do
        expect(method_call).to be_nil
      end
    end

    context "when the code is missing and the organization has several providers of that type" do
      let(:customer) { create(:customer, payment_provider: "stripe", payment_provider_code: nil) }

      it "raises" do
        expect { method_call }.to raise_error(BaseService::ServiceFailure)
      end
    end
  end

  describe "#legacy_payment_provider_customer" do
    subject(:method_call) { customer.legacy_payment_provider_customer }

    let(:customer) { create(:customer, payment_provider: "stripe", payment_provider_code: "stripe_us") }
    let(:stripe_us) { create(:stripe_provider, code: "stripe_us") }
    let(:stripe_eu) { create(:stripe_provider, code: "stripe_eu") }
    let(:stripe_us_customer) { create(:stripe_customer, customer:, payment_provider: stripe_us) }

    context "when the customer has a connection to the provider" do
      before do
        stripe_us_customer
        create(:gocardless_customer, customer:, is_default: true)
      end

      it "returns it, whatever the default connection" do
        expect(method_call).to eq(stripe_us_customer)
      end
    end

    context "when the customer has no connection to the provider" do
      before do
        stripe_us
        create(:stripe_customer, customer:, payment_provider: stripe_eu)
      end

      it "returns nil" do
        expect(method_call).to be_nil
      end
    end

    context "when the provider does not exist" do
      it "returns nil" do
        expect(method_call).to be_nil
      end

      context "when the customer has the manual connection, which has no provider" do
        before { create(:manual_payment_provider_customer, customer:) }

        it "returns nil" do
          expect(method_call).to be_nil
        end
      end
    end
  end

  describe "#integration_connection" do
    let_it_be(:customer) { create(:customer) }
    let_it_be(:default_connection) { create(:netsuite_customer, customer:, code: "netsuite_main") }

    it "returns the default connection of the category" do
      expect(customer.integration_connection("accounting")).to eq(default_connection)
    end

    it "returns nil when no connection is default in the category" do
      expect(customer.integration_connection("crm")).to be_nil
    end

    context "with a code" do
      let_it_be(:other_connection) { create(:xero_customer, customer:, code: "xero_main", is_default: false) }

      it "returns the connection matching the code rather than the default" do
        expect(customer.integration_connection("accounting", "xero_main")).to eq(other_connection)
      end

      it "returns nil for an unknown code" do
        expect(customer.integration_connection("accounting", "unknown")).to be_nil
      end

      it "returns nil when the code belongs to another category" do
        expect(customer.integration_connection("crm", "netsuite_main")).to be_nil
      end

      context "when the code belongs to another customer" do
        let(:other_customer) { create(:customer, organization: customer.organization) }

        before { create(:xero_customer, customer: other_customer, integration: other_connection.integration, code: "xero_other") }

        it "returns nil" do
          expect(customer.integration_connection("accounting", "xero_other")).to be_nil
        end
      end
    end

    context "with a blank code" do
      it "returns the default connection of the category" do
        expect(customer.integration_connection("accounting", "")).to eq(default_connection)
      end
    end
  end

  describe "#connections_for" do
    let_it_be(:customer, refind: true) { create(:customer) }
    let_it_be(:stripe_connection) { create(:stripe_customer, customer:, code: "stripe_us") }
    let(:gocardless_connection) { create(:gocardless_customer, customer:, code: "gocardless_eu") }

    let_it_be(:netsuite_connection) { create(:netsuite_customer, customer:, code: "netsuite_main") }
    let_it_be(:hubspot_connection) { create(:hubspot_customer, customer:, code: "hubspot_main") }

    before do
      gocardless_connection
      create(:stripe_customer, customer: create(:customer, organization: customer.organization), code: "stripe_other")
    end

    it "returns the payment provider customers for the payment category" do
      expect(customer.connections_for("payment")).to match_array([stripe_connection, gocardless_connection])
    end

    it "returns the integration customers of the category only" do
      expect(customer.connections_for("accounting")).to eq([netsuite_connection])
      expect(customer.connections_for("crm")).to eq([hubspot_connection])
    end

    it "returns an empty list for a category without connections" do
      expect(customer.connections_for("tax")).to eq([])
    end

    context "when a payment provider customer is discarded" do
      before { gocardless_connection.discard! }

      it "leaves it out" do
        expect(customer.connections_for("payment")).to eq([stripe_connection])
      end
    end
  end

  describe "#default_connection" do
    let(:customer) { create(:customer) }

    context "without any connection in the category" do
      it "returns nil" do
        expect(customer.default_connection("payment")).to be_nil
        expect(customer.default_connection("accounting")).to be_nil
      end
    end

    context "with a single payment connection that is not flagged as default" do
      before { create(:stripe_customer, customer:, code: "stripe_us", is_default: false) }

      it "returns nil" do
        expect(customer.default_connection("payment")).to be_nil
      end
    end

    context "with several payment connections and one default" do
      let(:gocardless_connection) { create(:gocardless_customer, customer:, code: "gocardless_eu", is_default: true) }

      before do
        gocardless_connection
        create(:stripe_customer, customer:, code: "stripe_us", is_default: false)
      end

      it "returns the default connection" do
        expect(customer.default_connection("payment")).to eq(gocardless_connection)
      end
    end

    context "with several payment connections and no default" do
      before do
        create(:stripe_customer, customer:, code: "stripe_us", is_default: false)
        create(:gocardless_customer, customer:, code: "gocardless_eu", is_default: false)
      end

      it "returns nil" do
        expect(customer.default_connection("payment")).to be_nil
      end
    end

    context "with integration connections in several categories" do
      let(:xero_connection) { create(:xero_customer, customer:, code: "xero_main", is_default: true) }
      let(:hubspot_connection) { create(:hubspot_customer, customer:, code: "hubspot_main", is_default: true) }

      before do
        xero_connection
        hubspot_connection
        create(:netsuite_customer, customer:, code: "netsuite_main", is_default: false)
      end

      it "returns the default among the connections of the category" do
        expect(customer.default_connection("accounting")).to eq(xero_connection)
      end

      it "returns the default of another category" do
        expect(customer.default_connection("crm")).to eq(hubspot_connection)
      end

      it "returns nil for a category without connections" do
        expect(customer.default_connection("tax")).to be_nil
      end
    end

    context "with a tax connection" do
      let(:avalara_connection) { create(:avalara_customer, customer:, code: "avalara_main", is_default: true) }

      before { avalara_connection }

      it "returns it for the tax category" do
        expect(customer.default_connection("tax")).to eq(avalara_connection)
      end
    end
  end

  describe "#connection_snapshot" do
    let(:customer) { create(:customer) }
    let(:stripe_connection) { create(:stripe_customer, customer:, code: "stripe_us", is_default: true) }
    let(:anrok_connection) { create(:anrok_customer, customer:, code: "anrok_main", is_default: true) }
    let(:netsuite_connection) { create(:netsuite_customer, customer:, code: "netsuite_main", is_default: true) }

    before do
      stripe_connection
      anrok_connection
      netsuite_connection
    end

    it "returns the default connection of every category that has one" do
      expect(customer.connection_snapshot).to eq(
        "payment" => stripe_connection,
        "tax" => anrok_connection,
        "accounting" => netsuite_connection
      )
    end

    context "when a category has a single connection that is not flagged as default" do
      let(:stripe_connection) { create(:stripe_customer, customer:, code: "stripe_us", is_default: false) }

      it "leaves that category out" do
        expect(customer.connection_snapshot).to eq(
          "tax" => anrok_connection,
          "accounting" => netsuite_connection
        )
      end
    end

    context "when the customer has no connection" do
      let(:other_customer) { create(:customer, organization: customer.organization) }

      it "returns an empty snapshot" do
        expect(other_customer.connection_snapshot).to eq({})
      end
    end
  end

  describe "#legacy_crm_customer" do
    subject(:method_call) { customer.legacy_crm_customer(type) }

    let(:customer) { create(:customer) }
    let(:type) { IntegrationCustomers::HubspotCustomer }

    context "without a CRM connection" do
      it "returns nil" do
        expect(method_call).to be_nil
      end
    end

    context "when the connection of the type is the default one" do
      let!(:hubspot_customer) { create(:hubspot_customer, customer:) }

      before { create(:salesforce_customer, customer:, is_default: false) }

      it "returns it" do
        expect(method_call).to eq(hubspot_customer)
      end
    end

    context "when the connection of the type is not the default one" do
      let!(:hubspot_customer) { create(:hubspot_customer, customer:, is_default: false) }

      before { create(:salesforce_customer, customer:) }

      it "returns it" do
        expect(method_call).to eq(hubspot_customer)
      end
    end

    context "when only another CRM type is connected" do
      before { create(:salesforce_customer, customer:) }

      it "returns nil" do
        expect(method_call).to be_nil
      end
    end

    context "when another customer has a connection of the type" do
      before { create(:hubspot_customer, customer: create(:customer, organization: customer.organization)) }

      it "returns nil" do
        expect(method_call).to be_nil
      end
    end
  end

  describe "#address_changed?" do
    context "when a billing address field changes" do
      it "returns true" do
        customer.address_line1 = "New Street"
        expect(customer.address_changed?).to be(true)
      end
    end

    context "when a shipping address field changes" do
      it "returns true" do
        customer.shipping_city = "New City"
        expect(customer.address_changed?).to be(true)
      end
    end

    context "when no address field changes" do
      it "returns false" do
        customer.name = "New Name"
        expect(customer.address_changed?).to be(false)
      end
    end

    context "when no field changes" do
      it "returns false" do
        expect(customer.address_changed?).to be(false)
      end
    end
  end

  describe "#default_payment_method" do
    let(:customer) { create(:customer) }

    before { payment_method }

    context "with default payment method" do
      let(:payment_method) { create(:payment_method, customer:, organization: customer.organization, is_default: true) }

      it "returns correct payment method" do
        expect(customer.default_payment_method.id).to eq(payment_method.id)
      end
    end

    context "without default payment method" do
      let(:payment_method) { create(:payment_method, customer:, organization: customer.organization, is_default: false) }

      it "returns nil" do
        expect(customer.default_payment_method).to eq(nil)
      end
    end
  end
end
