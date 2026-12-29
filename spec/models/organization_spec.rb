# frozen_string_literal: true

require "rails_helper"

RSpec.describe Organization do
  subject(:organization) do
    described_class.new(
      name: "PiedPiper",
      email: "foo@bar.com",
      country: "FR",
      invoice_footer: "this is an invoice footer"
    )
  end

  describe "enums" do
    it do
      expect(subject).to define_enum_for(:environment).backed_by_column_of_type(:enum).validating
        .with_values(production: "production", sandbox: "sandbox")
      expect(subject).to define_enum_for(:activation_status).backed_by_column_of_type(:enum).validating.with_prefix
        .with_values(pending_payment_method: "pending_payment_method", active: "active", deactivated: "deactivated")
      expect(subject).to define_enum_for(:deactivation_reason).backed_by_column_of_type(:enum)
        .validating(allowing_nil: true).with_prefix(:deactivated_for)
        .with_values(Organization::DEACTIVATION_REASONS)
      expect(subject).to define_enum_for(:document_numbering).validating
        .with_values(per_customer: 0, per_organization: 1)
    end
  end

  it "ignores the dropped columns" do
    expect(described_class.ignored_columns).to include("clickhouse_aggregation", "pre_filter_events", "clickhouse_deduplication_enabled")
  end

  it "lists the integrations" do
    expect(described_class::NON_PREMIUM_INTEGRATIONS).to eq(%w[anrok])
    expect(described_class::INTEGRATIONS).to eq(%w[anrok] + described_class::PREMIUM_INTEGRATIONS)
  end

  it "keeps the security logs for 90 days" do
    expect(described_class::SECURITY_LOGS_RETENTION_DAYS).to eq(90)
  end

  describe "normalizations" do
    it "sanitizes email on assignment" do
      organization.email = " hello@some\u200Bthing\u2013other.com "
      expect(organization.email).to eq("hello@something-other.com")
    end
  end

  describe "associations" do
    it do
      expect(subject).to belong_to(:production_organization).class_name("Organization").optional
        .inverse_of(:sandbox_organization)
      expect(subject).to belong_to(:deactivated_by_user).class_name("User").optional
      expect(subject).to have_one(:sandbox_organization).class_name("Organization")
        .with_foreign_key(:production_organization_id).inverse_of(:production_organization).dependent(:restrict_with_error)
      expect(subject).to have_one(:deletion_request).class_name("OrganizationDeletionRequest").inverse_of(:organization)
      expect(subject).to have_many(:stripe_payment_providers)
      expect(subject).to have_many(:gocardless_payment_providers)
      expect(subject).to have_many(:adyen_payment_providers)

      expect(subject).to have_many(:api_keys)
      expect(subject).to have_many(:billing_pauses)
      expect(subject).to have_many(:billing_entities).conditions(archived_at: nil)
      expect(subject).to have_many(:all_billing_entities).class_name("BillingEntity")
      expect(subject).to have_many(:pricing_units)
      expect(subject).to have_many(:product_categories)
      expect(subject).to have_many(:products)
      expect(subject).to have_many(:product_filters)
      expect(subject).to have_many(:rate_cards)
      expect(subject).to have_many(:rate_card_rates)
      expect(subject).to have_many(:catalog_plans)
      expect(subject).to have_many(:customers)
      expect(subject).to have_many(:subscriptions)
      expect(subject).to have_many(:contracts)
      expect(subject).to have_many(:activation_rules).class_name("Subscription::ActivationRule")
      expect(subject).to have_many(:credit_notes)
      expect(subject).to have_many(:billing_operations)
      expect(subject).to have_many(:invoices)
      expect(subject).to have_many(:fees)
      expect(subject).to have_many(:applied_coupons)
      expect(subject).to have_many(:wallets)
      expect(subject).to have_many(:wallet_transactions)
      expect(subject).to have_one(:default_billing_entity).class_name("BillingEntity")
      expect(subject).to have_many(:webhook_endpoints)
      expect(subject).to have_many(:streaming_destinations).class_name("StreamingDestinations::BaseDestination")
      expect(subject).to have_many(:webhooks)
      expect(subject).to have_many(:recurring_aggregation_snapshots)
      expect(subject).to have_many(:contract_recurring_aggregation_snapshots)
      expect(subject).to have_many(:hubspot_integrations)
      expect(subject).to have_many(:netsuite_integrations)
      expect(subject).to have_many(:xero_integrations)
      expect(subject).to have_many(:quickbooks_integrations)
      expect(subject).to have_one(:salesforce_integration)
      expect(subject).to have_many(:agent_storefront_integrations)
      expect(subject).to have_many(:data_exports)
      expect(subject).to have_many(:dunning_campaigns)
      expect(subject).to have_many(:daily_usages)
      expect(subject).to have_many(:invoice_custom_sections)
      expect(subject).to have_many(:ai_conversations)
      expect(subject).to have_many(:manual_invoice_custom_sections).conditions(section_type: "manual")
      expect(subject).to have_many(:payment_methods)
      expect(subject).to have_many(:system_generated_invoice_custom_sections).conditions(section_type: "system_generated")

      expect(subject).to have_many(:features).class_name("Entitlement::Feature")
      expect(subject).to have_many(:privileges).class_name("Entitlement::Privilege")
      expect(subject).to have_many(:entitlements).class_name("Entitlement::Entitlement")
      expect(subject).to have_many(:entitlement_values).class_name("Entitlement::EntitlementValue")
      expect(subject).to have_many(:subscription_feature_removals).class_name("Entitlement::SubscriptionFeatureRemoval")

      expect(subject).to have_many(:usage_attribution_types)
      expect(subject).to have_many(:usage_attribution_values)
      expect(subject).to have_many(:x402_connections).class_name("X402::Connection")
      expect(subject).to have_many(:x402_settlements).class_name("X402::Settlement")
      expect(subject).to have_many(:x402_sign_in_nonces).class_name("X402::SignInNonce")
      expect(subject).to have_many(:scim_tokens)
      expect(subject).to have_many(:scim_identities)
      expect(subject).to have_many(:scim_groups)
      expect(subject).to have_many(:scim_group_members)
      expect(subject).to have_many(:scim_group_roles)

      expect(subject).to have_one(:applied_dunning_campaign).conditions(applied_to_organization: true)
      expect(subject).to have_many(:pending_vies_checks)
      expect(subject).to have_many(:order_forms)
      expect(subject).to have_many(:orders)
      expect(subject).to have_many(:triggered_alerts).class_name("UsageMonitoring::TriggeredAlert")
        .conditions(kind: "triggered")
      expect(subject).to have_many(:contract_alerts).class_name("UsageMonitoring::ContractAlert")
      expect(subject).to have_many(:contract_activities).class_name("UsageMonitoring::ContractActivity")
    end
  end

  describe "Clickhouse associations", clickhouse: true do
    it { is_expected.to have_many(:activity_logs).class_name("Clickhouse::ActivityLog") }
  end

  it "sets the default value to true" do
    expect(organization.finalize_zero_amount_invoice).to eq true
  end

  it_behaves_like "paper_trail traceable"

  describe "Validations" do
    it do
      expect(subject).to validate_inclusion_of(:default_currency).in_array(described_class.currency_list)
      expect(subject).to validate_numericality_of(:pagination_max_page_size).only_integer.is_greater_than(0).allow_nil
    end

    it "is valid with valid attributes" do
      expect(organization).to be_valid
    end

    it "caps a changed net_payment_term at 365" do
      expect(organization).to allow_value(365).for(:net_payment_term)
      expect(organization).not_to allow_value(366).for(:net_payment_term)
    end

    it "keeps a net_payment_term stored above 365 valid while it is unchanged" do
      organization.net_payment_term = 400
      organization.clear_changes_information

      expect(organization).to be_valid
    end

    it "is not valid without name" do
      organization.name = nil

      expect(organization).not_to be_valid
    end

    it "is invalid with invalid email" do
      organization.email = "foo.bar"

      expect(organization).not_to be_valid
    end

    it "is invalid with invalid country" do
      organization.country = "ZWX"

      expect(organization).not_to be_valid

      organization.country = ""

      expect(organization).not_to be_valid
    end

    it "validates the language code" do
      organization.document_locale = nil
      expect(organization).not_to be_valid

      organization.document_locale = "en"
      expect(organization).to be_valid

      organization.document_locale = "foo"
      expect(organization).not_to be_valid

      organization.document_locale = ""
      expect(organization).not_to be_valid
    end

    it "is invalid with invalid invoice footer" do
      organization.invoice_footer = SecureRandom.alphanumeric(601)

      expect(organization).not_to be_valid
    end

    it "is valid with logo" do
      organization.logo.attach(
        io: File.open(Rails.root.join("spec/factories/images/logo.png")),
        content_type: "image/png",
        filename: "logo"
      )

      expect(organization).to be_valid
    end

    it "is invalid with too big logo" do
      organization.logo.attach(
        io: File.open(Rails.root.join("spec/factories/images/big_sized_logo.jpg")),
        content_type: "image/jpeg",
        filename: "logo"
      )

      expect(organization).not_to be_valid
    end

    it "is invalid with unsupported logo content type" do
      organization.logo.attach(
        io: File.open(Rails.root.join("spec/factories/images/logo.gif")),
        content_type: "image/gif",
        filename: "logo"
      )

      expect(organization).not_to be_valid
    end

    it "is invalid with invalid timezone" do
      organization.timezone = "foo"

      expect(organization).not_to be_valid
    end

    it "is valid with email_settings" do
      organization.email_settings = ["invoice.finalized", "credit_note.created", "payment_receipt.created"]

      expect(organization).to be_valid
    end

    it "is invalid with non permitted email_settings value" do
      organization.email_settings = ["email.not_permitted"]

      expect(organization).not_to be_valid
      expect(organization.errors.first.attribute).to eq(:email_settings)
      expect(organization.errors.first.type).to eq(:unsupported_value)
    end

    it "locks the tax determining fields in the customer portal by default" do
      expect(described_class.new.customer_portal_locked_fields).to match_array(described_class::DEFAULT_CUSTOMER_PORTAL_LOCKED_FIELDS)
      expect(described_class::DEFAULT_CUSTOMER_PORTAL_LOCKED_FIELDS).to match_array(%w[country zipcode tax_identification_number])
    end

    it "is valid with every customer portal field locked" do
      organization.customer_portal_locked_fields = described_class::CUSTOMER_PORTAL_FIELDS

      expect(organization).to be_valid
    end

    it "is invalid with non permitted customer_portal_locked_fields value" do
      organization.customer_portal_locked_fields = ["currency"]

      expect(organization).not_to be_valid
      expect(organization.errors.first.attribute).to eq(:customer_portal_locked_fields)
      expect(organization.errors.first.type).to eq(:unsupported_value)
    end

    it "dont allow finalize_zero_amount_invoice with null value" do
      expect(organization.finalize_zero_amount_invoice).to eq true
      organization.finalize_zero_amount_invoice = nil

      expect(organization).not_to be_valid
    end

    it "allows document_url_expiration_days between 30 and 120" do
      expect(organization.document_url_expiration_days).to eq(30)
      expect(organization).to validate_numericality_of(:document_url_expiration_days)
        .only_integer.is_greater_than_or_equal_to(30).is_less_than_or_equal_to(120)
    end

    describe "of hmac key uniqueness" do
      before { create(:organization) }

      it { is_expected.to validate_uniqueness_of(:hmac_key) }
    end

    describe "of hmac key presence" do
      subject { organization }

      context "with a new record" do
        let(:organization) { build(:organization) }

        it { is_expected.not_to validate_presence_of(:hmac_key) }
      end

      context "with a persisted record" do
        let(:organization) { create(:organization) }

        it { is_expected.to validate_presence_of(:hmac_key) }
      end
    end

    describe "of slug" do
      it "validates length, format, and exclusion" do
        organization.slug = "ab"
        expect(organization).not_to be_valid

        organization.slug = "a" * 41
        expect(organization).not_to be_valid

        organization.slug = "-invalid"
        expect(organization).not_to be_valid

        organization.slug = "customers"
        expect(organization).not_to be_valid

        organization.slug = "valid-slug"
        expect(organization).to be_valid
      end

      it "validates presence on persisted record" do
        persisted_org = create(:organization)
        persisted_org.slug = nil
        expect(persisted_org).not_to be_valid
      end
    end

    describe "of the defaults" do
      subject(:organization) { create(:organization) }

      it "is an active production organization, not self-serve and unlinked" do
        expect(organization.reload).to have_attributes(self_serve: false, environment: "production",
          production_organization_id: nil, activation_status: "active")
      end
    end

    describe "of activation_status" do
      let(:self_serve_production) { create(:organization, :self_serve) }
      let(:regular) { create(:organization) }
      let(:sandbox) { create(:organization, :self_serve, :sandbox, production_organization: self_serve_production) }

      context "with a self-serve production organization waiting for a payment method" do
        subject(:organization) { build(:organization, :self_serve, activation_status: "pending_payment_method") }

        it { is_expected.to be_valid }
      end

      context "with a regular organization waiting for a payment method" do
        subject(:organization) { build(:organization, activation_status: "pending_payment_method") }

        it "is invalid" do
          expect(organization).not_to be_valid
          expect(organization.errors.to_hash).to eq(activation_status: ["value_is_invalid"])
        end
      end

      context "with a self-serve sandbox waiting for a payment method" do
        subject(:organization) do
          build(:organization, :self_serve, :sandbox, production_organization: self_serve_production,
            activation_status: "pending_payment_method")
        end

        it "is invalid" do
          expect(organization).not_to be_valid
          expect(organization.errors.to_hash).to eq(activation_status: ["value_is_invalid"])
        end
      end

      context "with an unknown value" do
        before { organization.activation_status = "suspended" }

        it "is invalid" do
          expect(organization).not_to be_valid
          expect(organization.errors.to_hash).to eq(activation_status: ["value_is_invalid"])
        end
      end

      it "refuses a waiting regular organization in the database, for writes that skip validations" do
        expect { regular.update_columns(activation_status: "pending_payment_method") } # rubocop:disable Rails/SkipsModelValidations
          .to raise_error(ActiveRecord::StatementInvalid, /check_organizations_on_activation_status/)
      end

      it "refuses a waiting sandbox in the database, for writes that skip validations" do
        expect { sandbox.update_columns(activation_status: "pending_payment_method") } # rubocop:disable Rails/SkipsModelValidations
          .to raise_error(ActiveRecord::StatementInvalid, /check_organizations_on_activation_status/)
      end
    end

    describe "of the deactivation" do
      subject(:organization) { build(:organization, :deactivated, deactivation_reason:, deactivation_note:) }

      let(:deactivation_reason) { "fraud" }
      let(:deactivation_note) { nil }

      it { is_expected.to be_valid }

      it "accepts a sales-led production organization" do
        expect(organization.self_serve).to be(false)
        expect(organization.save).to be(true)
      end

      context "with the other reason and no note" do
        let(:deactivation_reason) { "other" }
        let(:deactivation_note) { " " }

        it "is invalid" do
          expect(organization).not_to be_valid
          expect(organization.errors.to_hash).to eq(deactivation_note: ["value_is_mandatory"])
        end
      end

      context "with the other reason and a note" do
        let(:deactivation_reason) { "other" }
        let(:deactivation_note) { "Chargeback dispute pending" }

        it { is_expected.to be_valid }
      end

      context "with a note that is too long" do
        let(:deactivation_note) { "a" * (Organization::DEACTIVATION_NOTE_MAX_LENGTH + 1) }

        it "is invalid" do
          expect(organization).not_to be_valid
          expect(organization.errors.to_hash.keys).to eq([:deactivation_note])
        end
      end

      context "with an unknown reason" do
        let(:deactivation_reason) { "bored" }

        it "is invalid" do
          expect(organization).not_to be_valid
          expect(organization.errors.to_hash).to eq(deactivation_reason: ["value_is_invalid"])
        end
      end

      context "without a reason" do
        let(:deactivation_reason) { nil }

        it "is invalid" do
          expect(organization).not_to be_valid
          expect(organization.errors.to_hash).to eq(deactivation_reason: ["value_is_mandatory"])
        end
      end

      context "with a sandbox" do
        subject(:organization) do
          build(:organization, :sandbox, :deactivated, production_organization: create(:organization))
        end

        it "is invalid" do
          expect(organization).not_to be_valid
          expect(organization.errors.to_hash).to eq(activation_status: ["value_is_invalid"])
        end
      end

      context "with deactivation fields on an active organization" do
        subject(:organization) { build(:organization, deactivation_reason: "fraud") }

        it "is invalid" do
          expect(organization).not_to be_valid
          expect(organization.errors.to_hash).to eq(activation_status: ["value_is_invalid"])
        end
      end

      describe "in the database, for writes that skip validations" do
        let(:active) { create(:organization) }
        let(:deactivated) { create(:organization, :deactivated) }
        let(:sandbox) { create(:organization, :sandbox, production_organization: active) }
        let(:user) { create(:user) }

        it "refuses a deactivated sandbox" do
          expect do
            sandbox.update_columns(activation_status: "deactivated", deactivation_reason: "fraud", deactivated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
          end.to raise_error(ActiveRecord::StatementInvalid, /check_organizations_on_activation_status/)
        end

        it "refuses a deactivated organization without a reason" do
          expect { active.update_columns(activation_status: "deactivated", deactivated_at: Time.current) } # rubocop:disable Rails/SkipsModelValidations
            .to raise_error(ActiveRecord::StatementInvalid, /check_organizations_on_deactivation/)
        end

        it "refuses the other reason without a note" do
          expect { deactivated.update_columns(deactivation_reason: "other", deactivation_note: "  ") } # rubocop:disable Rails/SkipsModelValidations
            .to raise_error(ActiveRecord::StatementInvalid, /check_organizations_on_deactivation/)
        end

        it "refuses deactivation fields left on an active organization" do
          expect { deactivated.update_columns(activation_status: "active") } # rubocop:disable Rails/SkipsModelValidations
            .to raise_error(ActiveRecord::StatementInvalid, /check_organizations_on_deactivation/)
        end

        it "refuses a deactivating user on an active organization" do
          expect { active.update_columns(deactivated_by_user_id: user.id) } # rubocop:disable Rails/SkipsModelValidations
            .to raise_error(ActiveRecord::StatementInvalid, /check_organizations_on_deactivation/)
        end
      end
    end

    describe "of self_serve" do
      it "is invalid without a value" do
        organization.self_serve = nil

        expect(organization).not_to be_valid
        expect(organization.errors.to_hash).to eq(self_serve: ["value_is_invalid"])
      end
    end

    describe "of the sandbox link" do
      let(:production) { create(:organization) }

      context "with a sandbox linked to a production organization" do
        subject(:organization) { build(:organization, :sandbox, production_organization: production) }

        it { is_expected.to be_valid }
      end

      context "with a sandbox without a production organization" do
        subject(:organization) { build(:organization, environment: "sandbox") }

        it "is invalid" do
          expect(organization).not_to be_valid
          expect(organization.errors.to_hash).to eq(production_organization_id: ["value_is_mandatory"])
        end
      end

      context "with a production organization with a link" do
        subject(:organization) { build(:organization, production_organization: production) }

        it "is invalid" do
          expect(organization).not_to be_valid
          expect(organization.errors.to_hash).to eq(production_organization_id: ["value_must_be_blank"])
        end
      end

      context "with a sandbox linked to another sandbox" do
        subject(:organization) { build(:organization, :sandbox, production_organization: other_sandbox) }

        let(:other_sandbox) { create(:organization, :sandbox, production_organization: production) }

        it "is invalid" do
          expect(organization).not_to be_valid
          expect(organization.errors.to_hash).to eq(production_organization_id: ["value_is_invalid"])
        end
      end

      context "with a sandbox linked to an organization that does not exist" do
        subject(:organization) { build(:organization, environment: "sandbox", production_organization_id: SecureRandom.uuid) }

        it "is invalid" do
          expect(organization).not_to be_valid
          expect(organization.errors.to_hash).to eq(production_organization_id: ["value_is_invalid"])
        end
      end

      context "with a sandbox linked to itself" do
        subject(:organization) { create(:organization, :sandbox, production_organization: production) }

        before { organization.production_organization_id = organization.id }

        it "is invalid" do
          expect(organization).not_to be_valid
          expect(organization.errors.to_hash).to eq(production_organization_id: ["value_is_invalid"])
        end
      end

      context "with an organization that owns a sandbox turned into a sandbox" do
        subject(:organization) { production }

        before do
          create(:organization, :sandbox, production_organization: production)
          production.assign_attributes(environment: "sandbox", production_organization: create(:organization))
        end

        it "is invalid" do
          expect(organization).not_to be_valid
          expect(organization.errors.to_hash).to eq(environment: ["value_is_invalid"])
        end
      end

      context "with a second sandbox of the same production organization" do
        subject(:organization) { build(:organization, :sandbox, production_organization: production) }

        before { create(:organization, :sandbox, production_organization: production) }

        it "is invalid, and refused by the unique index" do
          expect(organization).not_to be_valid
          expect(organization.errors.to_hash).to eq(production_organization_id: ["value_already_exist"])
          expect { organization.save(validate: false) }.to raise_error(ActiveRecord::RecordNotUnique)
        end
      end

      context "when destroying a production organization that owns a sandbox" do
        before { create(:organization, :sandbox, production_organization: production) }

        it "refuses with an error and keeps both organizations" do
          expect(production.destroy).to be(false)
          expect(production.errors.details[:base]).to eq([{error: :"restrict_dependent_destroy.has_one", record: "sandbox organization"}])
          expect(described_class.where(id: production.id)).to exist
        end
      end

      it "refuses a sandbox without a link in the database, for writes that skip validations" do
        expect { production.update_columns(environment: "sandbox") } # rubocop:disable Rails/SkipsModelValidations
          .to raise_error(ActiveRecord::StatementInvalid, /check_organizations_on_environment_link/)
      end

      it "refuses a self link in the database, for writes that skip validations" do
        expect { production.update_columns(environment: "sandbox", production_organization_id: production.id) } # rubocop:disable Rails/SkipsModelValidations
          .to raise_error(ActiveRecord::StatementInvalid, /check_organizations_on_production_organization_not_self/)
      end
    end

    describe "of premium_integrations inclusion" do
      context "when it includes an invalid integration" do
        subject(:organization) { build(:organization, premium_integrations: ["invalid_integration"]) }

        it do
          expect(subject).not_to be_valid
          expect(organization.errors.to_hash).to eq(premium_integrations: ["value_is_invalid"])
        end
      end

      context "when it includes a valid integration" do
        subject(:organization) { build(:organization, :premium) }

        it { is_expected.to be_valid }
      end

      context "when it includes quickbooks" do
        subject(:organization) { build(:organization, premium_integrations: ["quickbooks"]) }

        it { is_expected.to be_valid }
      end
    end
  end

  describe "#save" do
    subject { organization.save! }

    context "with a new record" do
      let(:organization) { build(:organization) }
      let(:used_hmac_key) { create(:organization).hmac_key }
      let(:unique_hmac_key) { SecureRandom.uuid }

      before do
        allow(SecureRandom).to receive(:uuid).and_return(used_hmac_key, unique_hmac_key)
      end

      it "sets document number prefix of organization" do
        subject

        expect(organization.document_number_prefix)
          .to eq "#{organization.name.first(3).delete(" ").upcase}-#{organization.id.last(4).upcase}"
      end

      it "sets unique hmac key" do
        expect { subject }.to change(organization, :hmac_key).to unique_hmac_key
      end

      context "with a name that upcasing lengthens" do
        let(:organization) { build(:organization, name: "\u00DF\u00DF\u00DF Corp") }

        it "keeps the prefix within its limit" do
          subject

          expect(organization.document_number_prefix).to eq("SSS-#{organization.id.last(4).upcase}")
        end
      end

      context "with a name of two characters before a space" do
        let(:organization) { build(:organization, name: "ab Sandbox") }

        it "leaves the space out of the prefix" do
          subject

          expect(organization.document_number_prefix).to eq("AB-#{organization.id.last(4).upcase}")
        end
      end

      it "auto-generates slug from name when not provided" do
        org = build(:organization, name: "Acme Corporation", slug: nil)
        org.save!
        expect(org.slug).to eq("acme-corporation")
      end

      it "keeps provided slug when present" do
        org = build(:organization, name: "Acme Corporation", slug: "custom-slug")
        org.save!
        expect(org.slug).to eq("custom-slug")
      end
    end

    context "with a persisted record" do
      let(:organization) { create(:organization) }

      it "does not change document number prefix of organization" do
        expect { subject }.not_to change(organization, :document_number_prefix)
      end

      it "does not change the hmac key" do
        expect { subject }.not_to change(organization, :hmac_key)
      end
    end
  end

  describe ".pending_deletion" do
    let(:pending) { create(:organization, deletion_requested_at: Time.current) }

    before do
      pending
      create(:organization)
    end

    it "returns the organizations whose deletion was requested only" do
      expect(described_class.pending_deletion).to eq([pending])
    end
  end

  describe ".billing_paused" do
    include_context "with self-serve enabled"

    let(:deactivated) { create(:organization, :deactivated) }
    let(:active) { create(:organization) }
    let(:fraud_production) { create(:organization, :deactivated, deactivation_reason: "fraud") }
    let(:fraud_sandbox) { create(:organization, :sandbox, production_organization: fraud_production) }
    let(:overdue_sandbox) { create(:organization, :sandbox, production_organization: deactivated) }

    before do
      active
      overdue_sandbox
      fraud_sandbox
    end

    it "returns the deactivated organizations and the sandboxes their reason locks" do
      expect(described_class.billing_paused).to match_array([deactivated, fraud_production, fraud_sandbox])
    end

    context "with self-serve disabled" do
      let(:self_serve_env) { super().merge("LAGO_SELF_SERVE_ENABLED" => "false") }

      it "returns no organization" do
        expect(described_class.billing_paused).to be_empty
      end
    end
  end

  describe ".without_paused_billing" do
    include_context "with self-serve enabled"

    let(:deactivated) { create(:organization, :deactivated) }
    let(:active) { create(:organization) }

    before { deactivated }

    it "leaves out the paused organizations" do
      expect(described_class.without_paused_billing).to eq([active])
    end

    it "leaves out a reactivated organization until its pause is settled" do
      billing_pause = create(:organization_billing_pause, organization: active)
      expect(described_class.without_paused_billing).to be_empty
      expect(described_class.closed_to_new_billing).to match_array([active, deactivated])
      expect(active.billing_on_hold?).to be(true)

      billing_pause.update!(settled_at: Time.current)
      expect(described_class.without_paused_billing).to eq([active])
      expect(active.billing_on_hold?).to be(false)
    end
  end

  describe ".closed_to_new_billing" do
    include_context "with self-serve enabled"

    let(:pending_deletion) { create(:organization, deletion_requested_at: Time.current) }
    let(:deactivated) { create(:organization, :deactivated) }
    let(:active) { create(:organization) }

    before { active }

    it "returns the organizations pending deletion and the paused ones" do
      expect(described_class.closed_to_new_billing).to match_array([pending_deletion, deactivated])
    end

    context "with self-serve disabled" do
      let(:self_serve_env) { super().merge("LAGO_SELF_SERVE_ENABLED" => "false") }

      it "returns the organizations pending deletion only" do
        expect(described_class.closed_to_new_billing).to eq([pending_deletion])
      end
    end
  end

  describe "realtime usage ingestion dates" do
    let(:organization) { create(:organization, feature_flags:) }
    let(:feature_flags) { [] }
    let(:dates) { organization.reload.slice(:realtime_usage_ingestion_started_at, :realtime_usage_serving_starts_at).values }

    before { freeze_time }

    it "stays empty while the flag is off" do
      organization.enable_feature_flag!(:realtime_usage_alerts)

      expect(dates).to eq([nil, nil])
    end

    it "records when the flag is added, without opening serving" do
      organization.enable_feature_flag!(:realtime_usage)

      expect(dates).to eq([Time.current, nil])
    end

    it "keeps a serving date saved along with the flag" do
      organization.update!(feature_flags: %w[realtime_usage], realtime_usage_serving_starts_at: 2.hours.from_now)

      expect(dates).to eq([Time.current, 2.hours.from_now])
    end

    context "when the organization is created with the flag" do
      let(:feature_flags) { %w[realtime_usage] }

      it "records the creation" do
        expect(dates).to eq([Time.current, nil])
      end
    end

    context "when the organization is served from the buckets" do
      let(:organization) { create(:organization, :serving_realtime_usage, feature_flags: %w[realtime_usage]) }

      it "keeps both dates when another flag changes" do
        organization.enable_feature_flag!(:realtime_usage_alerts)

        expect(dates).to eq([Time.utc(2000), Time.utc(2000)])
      end

      it "clears both dates when the flag is removed" do
        organization.disable_feature_flag!(:realtime_usage)

        expect(dates).to eq([nil, nil])
      end

      it "starts over when the flag is removed then added back" do
        organization.disable_feature_flag!(:realtime_usage)
        organization.enable_feature_flag!(:realtime_usage)

        expect(dates).to eq([Time.current, nil])
      end
    end
  end

  describe ".with_any_premium_integrations" do
    it do
      create(:organization, premium_integrations: %w[okta xero from_email])
      create(:organization, premium_integrations: %w[okta])
      create(:organization, premium_integrations: %w[salesforce from_email])
      create(:organization, premium_integrations: %w[salesforce])

      expect(described_class.with_any_premium_integrations([]).count).to eq(0)
      expect(described_class.with_any_premium_integrations("okta").count).to eq(2)
      expect(described_class.with_any_premium_integrations(%w[okta from_email]).count).to eq(3)
      expect(described_class.with_any_premium_integrations(%w[okta salesforce]).count).to eq(4)
    end
  end

  describe "Premium integrations scopes" do
    it "returns the organization if the premium integration is enabled" do
      Organization::PREMIUM_INTEGRATIONS.each do |integration|
        expect(described_class.send("with_#{integration}_support")).to be_empty
        organization.update!(premium_integrations: [integration])
        expect(described_class.send("with_#{integration}_support")).to eq([organization])
        organization.update!(premium_integrations: [])
      end
    end

    it "does not return the organization for another premium integration" do
      organization.update!(premium_integrations: ["progressive_billing"])
      expect(described_class.with_okta_support).to be_empty
      expect(described_class.with_progressive_billing_support).to eq([organization])
    end
  end

  describe "#premium_integrations_enabled?" do
    described_class::PREMIUM_INTEGRATIONS.each do |integration|
      it_behaves_like "organization premium feature", integration
    end
  end

  describe "#can_create_billing_entity?", :premium do
    subject { organization.can_create_billing_entity? }

    context "when no premium multi entities integration is enabled" do
      it { is_expected.to eq(true) }

      context "when organization has one active billing entity" do
        before do
          create(:billing_entity, organization:)
        end

        it { is_expected.to eq(false) }
      end
    end

    context "when the premium multi_entities_pro integration is enabled" do
      before do
        organization.update!(premium_integrations: ["multi_entities_pro"])
      end

      it { is_expected.to eq(true) }

      context "when the organization has reached the limit" do
        before do
          create_list(:billing_entity, 2, organization:)
        end

        it { is_expected.to eq(false) }
      end

      context "when organization has archived billing entities" do
        before do
          create_list(:billing_entity, 2, :archived, organization:)
        end

        it { is_expected.to eq true }
      end
    end

    context "when the premium multi_entities_enterprise integration is enabled" do
      before do
        organization.update!(premium_integrations: ["multi_entities_enterprise"])
      end

      it { is_expected.to eq(true) }

      context "when the organization has some billing entities" do
        before do
          create_list(:billing_entity, 2, organization:)
        end

        it { is_expected.to eq(true) }
      end
    end
  end

  describe "#using_lifetime_usage?", :premium do
    it do
      expect(build(:organization, premium_integrations: ["lifetime_usage"])).to be_using_lifetime_usage
      expect(build(:organization, premium_integrations: ["progressive_billing"])).to be_using_lifetime_usage
      expect(build(:organization, premium_integrations: ["lifetime_usage", "progressive_billing"])).to be_using_lifetime_usage
      expect(build(:organization, premium_integrations: [])).not_to be_using_lifetime_usage
      expect(build(:organization, premium_integrations: ["okta"])).not_to be_using_lifetime_usage
    end
  end

  describe "#admins" do
    subject { organization.admins }

    let(:organization) { create(:organization) }
    let(:admin_role) { create(:role, :admin) }
    let(:finance_role) { create(:role, :finance) }
    let(:admin_membership) { create(:membership, organization:) }
    let(:admin_user) { admin_membership.user }

    before do
      create(:membership_role, membership: admin_membership, role: admin_role)
      create(:membership)

      non_admin = create(:membership, organization:)
      create(:membership_role, membership: non_admin, role: finance_role)

      revoked_admin = create(:membership, :revoked, organization:)
      create(:membership_role, membership: revoked_admin, role: admin_role)
    end

    it "returns admins of the organization" do
      expect(subject).to contain_exactly(admin_user)
    end
  end

  describe "#from_email_address" do
    it "returns the env var email" do
      expect(organization.from_email_address).to eq("noreply@getlago.com")
    end

    context "when organization from_email integration is enabled", :premium do
      it "returns the organization email" do
        organization.update!(premium_integrations: ["from_email"])
        expect(organization.from_email_address).to eq(organization.email)
      end
    end
  end

  describe "#default_billing_entity" do
    subject(:default_billing_entity) { organization.default_billing_entity }

    let(:organization) { create(:organization, billing_entities: []) }

    context "when the organization has no billing entities" do
      it { is_expected.to eq(nil) }
    end

    context "when the organization has one billing entity" do
      let(:billing_entity) { create(:billing_entity, organization:) }

      before { billing_entity }

      it { is_expected.to eq(billing_entity) }
    end

    context "when the organization has multiple billing entities" do
      let(:billing_entity_1) { create(:billing_entity, organization:, created_at: 1.day.ago) }
      let(:billing_entity_2) { create(:billing_entity, organization:, created_at: 2.days.ago) }
      let(:billing_entity_3) { create(:billing_entity, organization:, created_at: 3.days.ago, archived_at: Time.current) }

      before do
        billing_entity_1
        billing_entity_2
        billing_entity_3
      end

      it "returns the oldest active billing entity" do
        expect(default_billing_entity).to eq(billing_entity_2)
      end
    end
  end

  describe "#default_webhook_endpoint" do
    # Reloaded: creating an endpoint leaves the association of this instance loaded without it.
    subject(:default_webhook_endpoint) { organization.reload.default_webhook_endpoint }

    let(:organization) { create(:organization, webhook_url: nil) }

    context "when the organization has no webhook endpoint" do
      it { is_expected.to be_nil }
    end

    context "when the organization has several webhook endpoints" do
      let(:endpoints) { create_list(:webhook_endpoint, 3, organization:) }

      before { endpoints }

      it "returns the endpoint with the lowest id" do
        expect(default_webhook_endpoint).to eq(WebhookEndpoint.where(organization:).order(:id).first)
      end
    end
  end

  describe "#failed_tax_invoices_count" do
    subject(:failed_tax_invoices_count) { organization.failed_tax_invoices_count }

    let(:organization) { create(:organization) }
    let(:invoice1) { create(:invoice, organization:, status: :failed) }
    let(:invoice2) { create(:invoice, organization:, status: :failed) }
    let(:invoice3) { create(:invoice, organization:, status: :draft) }
    let(:error_detail1) do
      create(
        :error_detail,
        owner: invoice1,
        organization:,
        error_code: :tax_error,
        details: {
          tax_error: "productExternalIdUnknown"
        }
      )
    end
    let(:error_detail2) do
      create(
        :error_detail,
        owner: invoice2,
        organization:,
        error_code: :tax_error,
        details: {
          tax_error: "productExternalIdUnknown"
        }
      )
    end

    let(:failed_purchase) { create(:invoice, :credit_purchase, organization:, status: :failed, tax_status: :failed) }

    before do
      invoice1
      invoice2
      invoice3
      error_detail1
      error_detail2
      create(:error_detail, owner: failed_purchase, organization:, error_code: :tax_error, details: {tax_error: "productExternalIdUnknown"})
    end

    it "returns the count of failed tax invoices, without the failed credit purchases retried by hand" do
      expect(failed_tax_invoices_count).to eq(2)
    end
  end

  describe "default_currency" do
    let(:organization) { create(:organization, default_currency: "USD") }
    let(:billing_entity) { create(:billing_entity, organization:, default_currency: "EUR") }

    before do
      organization.default_billing_entity.update(default_currency: "GBP")
      billing_entity
    end

    it "ignores existing value in organization and uses value from default_billing_entity" do
      expect(organization.default_currency).to eq("GBP")
    end
  end

  describe "timezone" do
    let(:organization) { create(:organization, timezone: "UTC") }
    let(:billing_entity) { create(:billing_entity, organization:, timezone: "America/New_York") }

    before do
      organization.default_billing_entity.update(timezone: "Europe/London")
      billing_entity
    end

    it "ignores existing value in organization and uses value from default_billing_entity" do
      expect(organization.timezone).to eq("Europe/London")
    end
  end

  describe "postgres_events_store?" do
    let(:organization) { create(:organization, clickhouse_events_store: true) }

    it "returns true if postgres_events_store is true" do
      expect(organization).not_to be_postgres_events_store
      expect(organization).to be_clickhouse_events_store
    end

    context "when clickhouse_events_store is false" do
      let(:organization) { create(:organization, clickhouse_events_store: false) }

      it "returns false" do
        expect(organization).not_to be_clickhouse_events_store
        expect(organization).to be_postgres_events_store
      end
    end
  end

  describe "#events_store" do
    it "returns the events store" do
      expect(organization.events_store).to eq("postgres")
    end

    context "when clickhouse_events_store is true" do
      let(:organization) { create(:organization, clickhouse_events_store: true) }

      it "returns clickhouse" do
        expect(organization.events_store).to eq("clickhouse")
      end
    end
  end

  describe "#product_events_pipeline?" do
    subject { organization.product_events_pipeline? }

    let(:organization) { build_stubbed(:organization, feature_flags: ["product_catalog"]) }

    before { ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = "product_events_raw" }
    after { ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = nil }

    it { is_expected.to be(true) }

    context "without the product events topic" do
      before { ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = nil }

      it { is_expected.to be(false) }
    end

    context "without the product catalog" do
      let(:organization) { build_stubbed(:organization) }

      it { is_expected.to be(false) }
    end
  end

  describe "#catalog_wallets_enabled?" do
    subject { organization.catalog_wallets_enabled? }

    let(:organization) { build_stubbed(:organization, feature_flags: ["product_catalog", "catalog_wallets"]) }

    it { is_expected.to be(true) }

    context "without the catalog_wallets flag" do
      let(:organization) { build_stubbed(:organization, feature_flags: ["product_catalog"]) }

      it { is_expected.to be(false) }
    end
  end

  describe "#organization" do
    it "returns the organization" do
      expect(organization.organization).to eq(organization)
    end
  end

  # this requires double confirmation: value on the org + premium integration
  describe "#maximum_wallets_per_customer", :premium do
    subject { organization.maximum_wallets_per_customer }

    let(:organization) { create(:organization, max_wallets:, premium_integrations:) }
    let(:max_wallets) { nil }
    let(:premium_integrations) { [] }

    context "when no events_targeting_wallets premium integration is enabled" do
      context "when org has max_wallets set" do
        let(:max_wallets) { 15 }

        it "returns nil" do
          expect(subject).to eq(nil)
        end
      end

      context "when org has no max_wallets set" do
        it "returns nil" do
          expect(subject).to eq(nil)
        end
      end
    end

    context "when events_targeting_wallets premium integration is enabled" do
      let(:premium_integrations) { ["events_targeting_wallets"] }

      context "when org has max_wallets set" do
        let(:max_wallets) { 15 }

        it "returns max value" do
          expect(subject).to eq(15)
        end
      end

      context "when org has no max_wallets set" do
        it "returns nil" do
          expect(subject).to eq(nil)
        end
      end
    end
  end

  describe "#effective_environment" do
    subject(:organization) { build(:organization, :self_serve, :sandbox) }

    include_context "with self-serve enabled"

    it "is the stored environment" do
      expect(organization.effective_environment).to eq("sandbox")
    end

    context "with self-serve disabled" do
      let(:self_serve_env) { super().merge("LAGO_SELF_SERVE_ENABLED" => "false") }

      it "is production whatever the stored environment" do
        expect(organization.effective_environment).to eq("production")
      end
    end
  end

  describe "#effective_activation_status" do
    subject(:organization) { build(:organization, :self_serve, activation_status:) }

    include_context "with self-serve enabled"

    let(:activation_status) { "pending_payment_method" }

    it "is the stored status" do
      expect(organization.effective_activation_status).to eq("pending_payment_method")
    end

    context "with an active organization" do
      let(:activation_status) { "active" }

      it "is active" do
        expect(organization.effective_activation_status).to eq("active")
      end
    end

    context "with self-serve disabled" do
      let(:self_serve_env) { super().merge("LAGO_SELF_SERVE_ENABLED" => "false") }

      it "is active whatever the stored status" do
        expect(organization.effective_activation_status).to eq("active")
      end
    end
  end

  describe "#awaiting_payment_method?" do
    subject(:organization) { build(:organization, :self_serve, activation_status:) }

    include_context "with self-serve enabled"

    let(:activation_status) { "pending_payment_method" }

    it "is true for a pending organization" do
      expect(organization.awaiting_payment_method?).to be(true)
    end

    context "with an active organization" do
      let(:activation_status) { "active" }

      it "is false" do
        expect(organization.awaiting_payment_method?).to be(false)
      end
    end

    context "with self-serve disabled" do
      let(:self_serve_env) { super().merge("LAGO_SELF_SERVE_ENABLED" => "false") }

      it "is false for a pending organization" do
        expect(organization.awaiting_payment_method?).to be(false)
      end
    end
  end

  describe "#pending_deletion?" do
    subject(:organization) { build(:organization, deletion_requested_at:) }

    let(:deletion_requested_at) { Time.current }

    it "is true once a deletion was requested" do
      expect(organization.pending_deletion?).to be(true)
    end

    context "without a deletion request" do
      let(:deletion_requested_at) { nil }

      it "is false" do
        expect(organization.pending_deletion?).to be(false)
      end
    end
  end

  describe "#x402_payments_enabled?" do
    subject(:organization) { build(:organization, feature_flags:) }

    let(:feature_flags) { ["x402_payments"] }

    context "with a premium license", :premium do
      it { expect(organization.x402_payments_enabled?).to be(true) }

      context "without the x402_payments flag" do
        let(:feature_flags) { [] }

        it { expect(organization.x402_payments_enabled?).to be(false) }
      end
    end

    context "without a premium license" do
      it { expect(organization.x402_payments_enabled?).to be(false) }
    end
  end

  describe "#fonoa_enabled?" do
    subject(:organization) { build(:organization, premium_integrations:) }

    let(:premium_integrations) { ["fonoa"] }

    context "with a premium license", :premium do
      it { expect(organization.fonoa_enabled?).to be(true) }

      context "without the fonoa premium integration" do
        let(:premium_integrations) { [] }

        it { expect(organization.fonoa_enabled?).to be(false) }
      end
    end

    context "without a premium license" do
      it { expect(organization.fonoa_enabled?).to be(false) }
    end
  end

  describe "#agent_storefront_enabled?" do
    subject(:organization) { build(:organization, premium_integrations:, feature_flags:) }

    let(:premium_integrations) { ["agent_storefront"] }
    let(:feature_flags) { [] }

    context "with a premium license", :premium do
      it { expect(organization.agent_storefront_enabled?).to be(true) }

      context "with a stale agent_storefront feature flag" do
        let(:feature_flags) { ["agent_storefront"] }

        it { expect(organization.agent_storefront_enabled?).to be(true) }
      end

      context "without the agent_storefront premium integration" do
        let(:premium_integrations) { [] }

        it { expect(organization.agent_storefront_enabled?).to be(false) }
      end
    end

    context "without a premium license" do
      it { expect(organization.agent_storefront_enabled?).to be(false) }
    end
  end

  describe ".deactivation_locks_sandbox?" do
    it "is true for fraud, terms_violation and compliance only" do
      locking = Organization::DEACTIVATION_REASONS.values.select { described_class.deactivation_locks_sandbox?(it) }

      expect(locking).to eq(%w[fraud terms_violation compliance])
      expect(described_class.deactivation_locks_sandbox?(:fraud)).to be(true)
      expect(described_class.deactivation_locks_sandbox?(nil)).to be(false)
    end
  end

  describe "#deactivated?" do
    subject(:organization) { build(:organization, :deactivated) }

    include_context "with self-serve enabled"

    it "is true for a deactivated organization" do
      expect(organization.deactivated?).to be(true)
    end

    it "is false for an active organization" do
      expect(build(:organization).deactivated?).to be(false)
    end

    context "with self-serve disabled" do
      let(:self_serve_env) { super().merge("LAGO_SELF_SERVE_ENABLED" => "false") }

      it "is false" do
        expect(organization.deactivated?).to be(false)
      end
    end
  end

  describe "#sandbox_locked? and #open?" do
    include_context "with self-serve enabled"

    let(:production) { create(:organization, :self_serve) }
    let(:sandbox) { create(:organization, :self_serve, :sandbox, production_organization: production) }

    it "opens an active production organization and its sandbox" do
      expect(production.open?).to be(true)
      expect(sandbox.sandbox_locked?).to be(false)
      expect(sandbox.open?).to be(true)
    end

    context "with a production organization waiting for a payment method" do
      let(:production) { create(:organization, :self_serve, activation_status: "pending_payment_method") }

      it "closes production and keeps the sandbox open" do
        expect(production.open?).to be(false)
        expect(sandbox.open?).to be(true)
      end
    end

    Organization::DEACTIVATION_REASONS.each_value do |reason|
      context "with a production organization deactivated for #{reason}" do
        let(:locks) { %w[fraud terms_violation compliance].include?(reason) }

        before do
          sandbox
          production.update!(activation_status: "deactivated", deactivation_reason: reason,
            deactivation_note: "Reason details", deactivated_at: Time.current)
        end

        it "closes production, and the sandbox only for the locking reasons" do
          expect(production.open?).to be(false)
          expect(production.sandbox_locked?).to be(false)
          expect(sandbox.reload.activation_status).to eq("active")
          expect(sandbox.sandbox_locked?).to be(locks)
          expect(sandbox.open?).to be(!locks)
        end
      end
    end

    context "with self-serve disabled" do
      let(:self_serve_env) { super().merge("LAGO_SELF_SERVE_ENABLED" => "false") }

      let(:production) { create(:organization, :self_serve, :deactivated, deactivation_reason: "fraud") }

      it "keeps everything open" do
        expect(production.open?).to be(true)
        expect(sandbox.open?).to be(true)
      end
    end
  end

  describe "#billing_paused?" do
    include_context "with self-serve enabled"

    let(:production) { create(:organization, :deactivated, deactivation_reason: reason) }
    let(:sandbox) { create(:organization, :sandbox, production_organization: production) }
    let(:reason) { "fraud" }

    it "is true for a deactivated production organization and for its sandbox when the reason locks it" do
      expect(production.billing_paused?).to be(true)
      expect(sandbox.billing_paused?).to be(true)
    end

    it "is false for an active organization" do
      expect(build(:organization).billing_paused?).to be(false)
    end

    context "with a reason that leaves the sandbox open" do
      let(:reason) { "payment_overdue" }

      it "pauses production only" do
        expect(production.billing_paused?).to be(true)
        expect(sandbox.billing_paused?).to be(false)
      end
    end

    context "with self-serve disabled" do
      let(:self_serve_env) { super().merge("LAGO_SELF_SERVE_ENABLED" => "false") }

      it "is false" do
        expect(production.billing_paused?).to be(false)
        expect(sandbox.billing_paused?).to be(false)
      end
    end
  end
end
