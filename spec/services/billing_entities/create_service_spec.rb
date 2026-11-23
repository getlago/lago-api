# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingEntities::CreateService do
  subject(:result) { described_class.call(organization:, params:) }

  include_context "with mocked security logger"

  let(:organization) { create_default(:organization) }
  let(:params) do
    {
      name: "Billing Entity",
      code: "billing-entity"
    }
  end

  context "with multi entities", :premium do
    let(:organization) { create(:organization, premium_integrations: ["multi_entities_pro"]) }

    it "produces an activity log" do
      expect(Utils::ActivityLog).to have_produced("billing_entities.created").after_commit.with(result.billing_entity)
    end
  end

  context "when lago freemium" do
    it "returns an error" do
      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
    end

    it_behaves_like "does not produce a security log" do
      before { result }
    end

    context "when the organization does not have active billing entities" do
      before do
        organization.billing_entities.each(&:discard)
      end

      it "creates a billing entity" do
        expect(result).to be_success
        expect(result.billing_entity).to be_persisted
        expect(result.billing_entity.name).to eq("Billing Entity")
        expect(result.billing_entity.code).to eq("billing-entity")
      end

      it_behaves_like "produces a security log", "billing_entity.created" do
        before { result }
      end

      it "tracks the creation only after commit" do
        expect { result }.to have_enqueued_job_after_commit(SegmentTrackJob)
      end

      it "mirrors the default alias into the structured payment term when net_payment_term is not provided" do
        expect(result).to be_success
        expect(result.billing_entity.reload.net_payment_term).to eq(0)
        expect(result.billing_entity.reload.payment_term).to eq("term_type" => "net", "days" => 0)
      end

      it "writes a provided payment_term with a null alias" do
        params[:payment_term] = {term_type: "end_of_month"}

        expect(result).to be_success
        expect(result.billing_entity.reload.payment_term).to eq("term_type" => "end_of_month")
        expect(result.billing_entity.reload.net_payment_term).to be_nil
      end

      it "returns a validation failure on an invalid payment_term shape" do
        params[:payment_term] = "not-an-object"

        expect(result).to be_failure
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:payment_term]).to eq(["invalid_format"])
      end

      it "does not set eu_tax_management when not provided" do
        expect(result).to be_success
        expect(result.billing_entity.eu_tax_management).to be false
      end

      it "sets eu_tax_management when explicitly provided" do
        params[:eu_tax_management] = true
        params[:country] = "fr"
        expect(result).to be_success
        expect(result.billing_entity.eu_tax_management).to be true
      end

      it "does not set premium attributes" do
        params.merge!(
          {
            timezone: "Europe/Paris",
            email_settings: ["invoice.finalized"],
            billing_configuration: {
              invoice_grace_period: 15,
              subscription_invoice_issuing_date_anchor: "current_period_end",
              subscription_invoice_issuing_date_adjustment: "keep_anchor"
            }
          }
        )

        expect(result).to be_success
        expect(result.billing_entity).to be_persisted
        expect(result.billing_entity.invoice_grace_period).to eq(0)
        expect(result.billing_entity.timezone).to eq("UTC")
        expect(result.billing_entity.email_settings).to be_empty
        expect(result.billing_entity.subscription_invoice_issuing_date_anchor).to eq("next_period_start")
        expect(result.billing_entity.subscription_invoice_issuing_date_adjustment).to eq("align_with_finalization_date")
      end

      context "when an id is provided in the params hash" do
        it "creates a billing entity with the provided id" do
          params[:id] = organization.id

          expect(result).to be_success
          expect(result.billing_entity.id).to eq(organization.id)
        end
      end
    end
  end

  context "when lago premium", :premium do
    context "when no multi_entity premium feature is enabled" do
      it "returns an error" do
        expect(result).to be_failure
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
      end

      it_behaves_like "does not produce a security log" do
        before { result }
      end
    end

    context "when multi_entities_pro premium feature is enabled" do
      let(:organization) do
        create(:organization, premium_integrations: ["multi_entities_pro"])
      end

      it "creates a billing entity with default document_numbering" do
        expect(organization.billing_entities.count).to eq(1)
        expect(result).to be_success
        expect(result.billing_entity).to be_persisted
        expect(result.billing_entity.name).to eq("Billing Entity")
        expect(result.billing_entity.code).to eq("billing-entity")
        expect(result.billing_entity.document_numbering).to eq("per_customer")
      end

      context "when creating billing entity with full data" do
        let(:params) do
          {
            name: "Billing Entity",
            code: "billing-entity",
            address_line1: "Address Line 1",
            address_line2: "Address Line 2",
            phone: "+49 30 1234567",
            city: "City",
            country: "fr",
            default_currency: "CHF",
            document_number_prefix: "ENT-1234",
            document_numbering: "per_customer",
            email: "test@lago.com",
            einvoicing: true,
            finalize_zero_amount_invoice: true,
            legal_name: "Legal Name",
            legal_number: "Legal Number",
            net_payment_term: 90,
            state: "State",
            tax_identification_number: "EU123456789",
            vat_rate: 1,
            zipcode: "12345",
            timezone: "Europe/Paris",
            email_settings: ["invoice.finalized", "credit_note.created"],
            billing_configuration: {
              invoice_grace_period: 15,
              invoice_footer: "Invoice Footer",
              document_locale: "fr",
              subscription_invoice_issuing_date_anchor: "current_period_end",
              subscription_invoice_issuing_date_adjustment: "keep_anchor"
            },
            eu_tax_management: true,
            logo: "data:image/png;base64,#{Base64.encode64(File.read("spec/factories/images/logo.png"))}"
          }
        end

        before do
          allow(Taxes::AutoGenerateService).to receive(:call)
        end

        it_behaves_like "refused on a shadow organization", BillingEntity

        it "creates a billing entity with full data" do
          expect(result).to be_success
          expect(result.billing_entity).to be_persisted
          expect(result.billing_entity.name).to eq("Billing Entity")
          expect(result.billing_entity.address_line1).to eq("Address Line 1")
          expect(result.billing_entity.address_line2).to eq("Address Line 2")
          expect(result.billing_entity.phone).to eq("+49 30 1234567")
          expect(result.billing_entity.city).to eq("City")
          expect(result.billing_entity.country).to eq("FR")
          expect(result.billing_entity.default_currency).to eq("CHF")
          expect(result.billing_entity.document_number_prefix).to eq("ENT-1234")
          expect(result.billing_entity.document_numbering).to eq("per_customer")
          expect(result.billing_entity.email).to eq("test@lago.com")
          expect(result.billing_entity.einvoicing).to eq(true)
          expect(result.billing_entity.finalize_zero_amount_invoice).to eq(true)
          expect(result.billing_entity.legal_name).to eq("Legal Name")
          expect(result.billing_entity.legal_number).to eq("Legal Number")
          expect(result.billing_entity.net_payment_term).to eq(90)
          expect(result.billing_entity.payment_term).to eq("term_type" => "net", "days" => 90)
          expect(result.billing_entity.state).to eq("State")
          expect(result.billing_entity.tax_identification_number).to eq("EU123456789")
          expect(result.billing_entity.vat_rate).to eq(1)
          expect(result.billing_entity.zipcode).to eq("12345")
          expect(result.billing_entity.timezone).to eq("Europe/Paris")
          expect(result.billing_entity.email_settings).to eq(["invoice.finalized", "credit_note.created"])
          expect(result.billing_entity.invoice_grace_period).to eq(15)
          expect(result.billing_entity.invoice_footer).to eq("Invoice Footer")
          expect(result.billing_entity.document_locale).to eq("fr")
          expect(result.billing_entity.subscription_invoice_issuing_date_anchor).to eq("current_period_end")
          expect(result.billing_entity.subscription_invoice_issuing_date_adjustment).to eq("keep_anchor")
          expect(result.billing_entity.eu_tax_management).to eq(true)
          expect(result.billing_entity.logo).to be_attached
          expect(Taxes::AutoGenerateService).to have_received(:call).with(organization:)
        end
      end

      context "when the organization is the shadow of a migration" do
        before { create(:billing_engine_migration, organization: create(:organization), shadow_organization: organization) }

        it "creates a billing entity that sends nothing out" do
          expect(result).to be_success
          expect(result.billing_entity).to be_persisted
        end

        context "with eu_tax_management" do
          let(:params) { {name: "Billing Entity", code: "billing-entity", country: "fr", eu_tax_management: true} }

          it "refuses with shadow_organization_outbound_disabled" do
            expect { result }.not_to change(BillingEntity, :count)

            expect(result.error).to be_a(BaseService::ForbiddenFailure)
            expect(result.error.code).to eq("shadow_organization_outbound_disabled")
          end
        end
      end

      context "when document_number_prefix is lowercase" do
        it "converts document_number_prefix to uppercase" do
          params[:document_number_prefix] = "abc"

          expect(result).to be_success
          expect(result.billing_entity.document_number_prefix).to eq("ABC")
        end
      end

      context "when document_number_prefix is invalid" do
        before { params[:document_number_prefix] = "aaaaaaaaaaaaaaa" }

        it "returns an error" do
          expect(result).to be_failure
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages[:document_number_prefix]).to eq(["value_is_too_long"])
        end
      end

      context "when billing entity outside the EU and eu_tax_management is true" do
        let(:tax_auto_generate_service) { instance_double(Taxes::AutoGenerateService) }

        before do
          params[:country] = "us"
          params[:eu_tax_management] = true

          allow(Taxes::AutoGenerateService).to receive(:new).and_return(tax_auto_generate_service)
          allow(tax_auto_generate_service).to receive(:call)
        end

        it "returns an error" do
          expect(result).to be_failure
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages).to eq({eu_tax_management: ["billing_entity_must_be_in_eu"]})
          expect(tax_auto_generate_service).not_to have_received(:call)
        end
      end

      context "with validation errors" do
        before do
          params[:country] = "---"
        end

        it "returns an error" do
          expect(result).to be_failure
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages[:country]).to eq(["not_a_valid_country_code"])
        end
      end

      context "when max billing entities limit is reached" do
        it "returns an error" do
          create(:billing_entity, organization:)

          expect(organization.billing_entities.count).to eq(2)
          expect(result).to be_failure
          expect(result.error).to be_a(BaseService::ForbiddenFailure)
        end
      end
    end

    context "when multi_entities_enterprise premium feature is enabled" do
      let(:organization) do
        create(:organization, premium_integrations: ["multi_entities_enterprise"])
      end

      it "creates a billing entity" do
        create(:billing_entity, organization:)

        expect(organization.billing_entities.count).to eq(2)
        expect(result).to be_success
        expect(result.billing_entity).to be_persisted
        expect(result.billing_entity.name).to eq("Billing Entity")
      end

      context "when record is invalid" do
        let(:params) { {name: nil, code: nil} }

        it "returns an error" do
          expect(result).to be_failure
          expect(result.error).to be_a(BaseService::ValidationFailure)
        end
      end

      context "when the organization is a sandbox" do
        let(:organization) do
          create(:organization, :sandbox, premium_integrations: ["multi_entities_enterprise"])
        end
        let(:params) { super().merge(country: "fr", einvoicing: true) }

        it "refuses e-invoicing" do
          expect(result).to be_failure
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages[:einvoicing]).to eq(["unavailable_in_sandbox"])
          expect(organization.billing_entities.where(code: "billing-entity")).not_to exist
        end
      end

      context "with tax codes and invoice custom section ids" do
        let(:tax) { create(:tax, organization:) }
        let(:section) { create(:invoice_custom_section, organization:) }
        let(:foreign_section) { create(:invoice_custom_section, organization: create(:organization)) }
        let(:params) { super().merge(tax_codes: [tax.code], invoice_custom_section_ids: [section.id, foreign_section.id]) }

        it "applies the taxes and the organization's sections" do
          expect(result).to be_success
          expect(result.billing_entity.taxes).to eq([tax])
          expect(result.billing_entity.selected_invoice_custom_sections).to eq([section])
        end

        context "with invoice custom section codes" do
          let(:foreign_section) { create(:invoice_custom_section, organization: create(:organization), code: section.code) }
          let(:params) { super().except(:invoice_custom_section_ids).merge(invoice_custom_section_codes: [section.code]) }

          before { foreign_section }

          it "applies only the organization's section" do
            expect(result).to be_success
            expect(result.billing_entity.selected_invoice_custom_sections).to eq([section])
            expect(foreign_section.billing_entity_applied_invoice_custom_sections).to be_empty
          end
        end

        context "with an unknown tax code" do
          let(:params) { super().merge(tax_codes: ["unknown"]) }

          it "fails without creating the billing entity" do
            expect { result }.not_to change(organization.all_billing_entities, :count)

            expect(result).to be_failure
            expect(result.error.error_code).to eq("tax_not_found")
          end
        end
      end
    end
  end

  context "when a concurrent request creates the same code", :premium do
    let(:organization) { create(:organization, premium_integrations: ["multi_entities_enterprise"]) }

    before do
      create(:billing_entity, organization:, code: "billing-entity")
      # The uniqueness validation ran before the concurrent request committed.
      allow_any_instance_of(ActiveRecord::Validations::UniquenessValidator).to receive(:validate_each) # rubocop:disable RSpec/AnyInstance
    end

    it "returns the validation error of a taken value" do
      expect(result.error.messages).to eq(code: ["value_already_exist"])
    end
  end
end
