# frozen_string_literal: true

require "rails_helper"

RSpec.describe Tax do
  subject(:tax) { create(:tax, applied_to_organization:) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:plan) { create_default(:plan) }

  let(:organization) { tax.organization }
  let(:applied_to_organization) { false }

  it { is_expected.to belong_to(:organization) }

  it { is_expected.to have_many(:billing_entities_taxes).dependent(:destroy) }
  it { is_expected.to have_many(:billing_entities).through(:billing_entities_taxes) }
  it { is_expected.to have_many(:catalog_plans).through(:plans_taxes) }
  it { is_expected.to have_many(:catalog_wallet_applied_taxes).dependent(:destroy) }

  it { expect(described_class).to be_soft_deletable }

  it_behaves_like "paper_trail traceable"

  describe "Scopes" do
    describe ".applied_to_billing_entity" do
      let(:billing_entity) { tax.organization.default_billing_entity }
      let(:other_tax) { create(:tax, organization: tax.organization) }

      before do
        create(:billing_entity_applied_tax, tax:, billing_entity:)
        other_tax
      end

      it "returns only the taxes applied to the given billing entity" do
        expect(described_class.applied_to_billing_entity(billing_entity)).to eq([tax])
      end
    end

    describe ".applied_to_organization" do
      let(:applied_tax) { create(:tax, organization: tax.organization, applied_to_organization: true) }

      before do
        tax
        applied_tax
      end

      it "returns only the taxes flagged as applied to the organization" do
        expect(described_class.applied_to_organization).to eq([applied_tax])
      end
    end
  end

  describe "validations" do
    it do
      expect(tax).to validate_presence_of(:name)
      expect(tax).to validate_presence_of(:rate)
      expect(tax).to validate_presence_of(:code)
    end

    describe "code validation" do
      let(:other_tax) { create(:tax, organization: tax.organization, code: tax.code) }

      it "refuses the code of a kept tax of the organization" do
        expect { other_tax }.to raise_error(ActiveRecord::RecordInvalid)
      end

      context "when the tax with that code is deleted" do
        before { tax.discard! }

        it "accepts the code" do
          expect(other_tax).to be_persisted
        end
      end
    end
  end

  describe ".customers_counts" do
    context "with one tax" do
      subject(:count) { described_class.customers_counts(organization_id: tax.organization_id, tax_ids: [tax.id]).fetch(tax.id, 0) }

      let(:customer) { create(:customer, organization: tax.organization) }

      before { create(:customer_applied_tax, customer:, tax:) }

      it "returns the number of attached customer" do
        expect(count).to eq(1)
      end

      context "when a customer of another organization is linked to the tax" do
        let(:other_organization) { create(:organization) }
        let(:other_customer) { create(:customer, organization: other_organization) }

        before do
          create(:customer_applied_tax, customer: other_customer, tax:, organization: other_organization)
        end

        it "counts only the customers of the tax's organization" do
          expect(count).to eq(1)
        end
      end

      context "when tax is applied to the billing_entity" do
        let(:applied_to_billing_entity_tax) { create(:billing_entity_applied_tax, tax:, billing_entity: tax.organization.default_billing_entity) }

        before do
          create(:customer, organization: tax.organization)
          applied_to_billing_entity_tax
        end

        it "returns the number of customer without tax" do
          expect(count).to eq(2)
        end
      end

      context "when tax is applied to multiple billing entities" do
        let(:organization) { tax.organization }
        let(:billing_entity) { organization.default_billing_entity }
        let(:billing_entity_2) { create(:billing_entity, organization:) }
        let(:billing_entity_3) { create(:billing_entity, organization:) }
        let(:applied_to_billing_entity_tax) { create(:billing_entity_applied_tax, tax:, billing_entity:) }
        let(:applied_to_billing_entity_tax_2) { create(:billing_entity_applied_tax, tax:, billing_entity: billing_entity_2) }
        let(:customer) { create(:customer, organization:) }
        let(:customer_2) { create(:customer, organization:, billing_entity: billing_entity_2) }
        let(:customer_3) { create(:customer, organization:, billing_entity: billing_entity_3) }
        let(:customer_4) { create(:customer, organization:, billing_entity: billing_entity_3) }
        let(:customer_4_applied_tax) { create(:customer_applied_tax, customer: customer_4, tax:) }

        before do
          applied_to_billing_entity_tax
          applied_to_billing_entity_tax_2
          customer_4_applied_tax
          customer
          customer_2
          customer_3
        end

        it "returns correct number of customers" do
          expect(count).to eq(3)
        end
      end

      context "when a discarded customer is linked to the tax" do
        let(:discarded_customer) { create(:customer, organization: tax.organization, deleted_at: Time.current) }

        before { create(:customer_applied_tax, customer: discarded_customer, tax:) }

        it "does not count the discarded customer" do
          expect(count).to eq(1) # 1 kept direct customer, the discarded one left out
        end
      end

      context "when a discarded customer belongs to a taxed billing entity" do
        before do
          create(:billing_entity_applied_tax, tax:, billing_entity: tax.organization.default_billing_entity)
          create(:customer, organization: tax.organization, deleted_at: Time.current)
        end

        it "does not count the discarded customer" do
          expect(count).to eq(1) # 1 direct customer, the discarded billing-entity customer left out
        end
      end

      context "when the taxed billing entity is discarded" do
        let(:billing_entity) { create(:billing_entity, organization: tax.organization) }

        before do
          create(:billing_entity_applied_tax, tax:, billing_entity:)
          create(:customer, organization: tax.organization, billing_entity:)
          billing_entity.discard!
        end

        it "does not count the customers of that billing entity" do
          expect(count).to eq(1) # 1 direct customer only
        end
      end

      context "when a customer of another organization belongs to a taxed billing entity" do
        let(:other_organization) { create(:organization) }
        let(:other_billing_entity) { create(:billing_entity, organization: other_organization) }

        before do
          create(:billing_entity_applied_tax, tax:, billing_entity: tax.organization.default_billing_entity)
          create(:billing_entity_applied_tax, tax:, billing_entity: other_billing_entity, organization: other_organization)
          create(:customer, organization: other_organization, billing_entity: other_billing_entity)
        end

        it "does not count the customer of the other organization" do
          expect(count).to eq(1) # 1 direct customer only
        end
      end

      context "when a customer of a taxed billing entity has another tax" do
        let(:other_tax) { create(:tax, organization: tax.organization) }
        let(:customer_with_other_tax) { create(:customer, organization: tax.organization) }

        before do
          create(:billing_entity_applied_tax, tax:, billing_entity: tax.organization.default_billing_entity)
          create(:customer_applied_tax, customer: customer_with_other_tax, tax: other_tax)
        end

        it "does not count the customer with its own tax" do
          expect(count).to eq(1) # 1 direct customer, the customer with another tax left out
        end
      end
    end

    context "with several taxes" do
      subject(:counts) { described_class.customers_counts(organization_id: organization.id, tax_ids:) }

      let_it_be(:organization) { create(:organization) }
      let_it_be(:billing_entity) { organization.default_billing_entity }
      let_it_be(:direct_tax) { create(:tax, organization:) }
      let_it_be(:billing_entity_tax) { create(:tax, organization:) }
      let_it_be(:empty_tax) { create(:tax, organization:) }
      let_it_be(:discarded_only_tax) { create(:tax, organization:) }

      let(:tax_ids) { [direct_tax.id, billing_entity_tax.id, empty_tax.id, discarded_only_tax.id] }

      before_all do
        direct_customer = create(:customer, organization:)
        create(:customer_applied_tax, customer: direct_customer, tax: direct_tax)
        create(:customer_applied_tax, customer: create(:customer, organization:), tax: direct_tax)

        create(:billing_entity_applied_tax, tax: billing_entity_tax, billing_entity:)
        create(:customer, organization:)
        create(:customer_applied_tax, customer: direct_customer, tax: billing_entity_tax)

        create(:customer_applied_tax, customer: create(:customer, organization:, deleted_at: Time.current), tax: discarded_only_tax)

        other_organization = create(:organization)
        create(:customer_applied_tax, customer: create(:customer, organization: other_organization), tax: direct_tax, organization: other_organization)
      end

      it "returns the count of each tax in one call" do
        expect(counts).to eq(
          direct_tax.id => 2, # 2 direct customers, the customer of another organization left out
          billing_entity_tax.id => 2 # 1 direct customer + 1 billing-entity customer without tax
        )
      end

      it "leaves out taxes without customers, including those with only discarded customers" do
        expect(counts.keys).not_to include(empty_tax.id, discarded_only_tax.id)
      end

      it "matches the applicable customers of the organization for each tax" do
        taxes = [direct_tax, billing_entity_tax, empty_tax, discarded_only_tax]

        # The direct branch of `applicable_customers` does not filter on the organization.
        expect(taxes.to_h { [it.id, counts.fetch(it.id, 0)] })
          .to eq(taxes.to_h { [it.id, it.applicable_customers.where(organization_id: organization.id).count] })
      end
    end
  end

  describe "#applicable_customers" do
    subject(:applicable_customer_ids) { tax.applicable_customers.pluck(:id) }

    let(:organization) { create(:organization) }
    let(:tax) { create(:tax, organization:) }
    let(:direct_customer) { create(:customer, organization:) }

    before { create(:customer_applied_tax, customer: direct_customer, tax:) }

    context "when the tax is applied to no billing entity" do
      before { create(:customer, organization:) }

      it "returns only the customers linked to the tax" do
        expect(applicable_customer_ids).to eq([direct_customer.id])
      end
    end

    context "when the tax is applied to a billing entity" do
      let(:customer_without_tax) { create(:customer, organization:) }

      before do
        create(:billing_entity_applied_tax, tax:, billing_entity: organization.default_billing_entity, organization:)
        customer_without_tax
      end

      it "returns the customers linked to the tax and the customers without tax of the billing entity" do
        expect(applicable_customer_ids).to match_array([direct_customer.id, customer_without_tax.id])
      end

      context "when a customer of the billing entity has only another tax" do
        before do
          other_tax = create(:tax, organization:)
          create(:customer_applied_tax, customer: create(:customer, organization:), tax: other_tax)
        end

        it "does not return that customer" do
          expect(applicable_customer_ids).to match_array([direct_customer.id, customer_without_tax.id])
        end
      end

      context "when a customer belongs to a billing entity without the tax" do
        before do
          untaxed_billing_entity = create(:billing_entity, organization:)
          create(:customer, organization:, billing_entity: untaxed_billing_entity)
        end

        it "does not return that customer" do
          expect(applicable_customer_ids).to match_array([direct_customer.id, customer_without_tax.id])
        end
      end

      context "when a customer belongs to a discarded billing entity with the tax" do
        before do
          discarded_billing_entity = create(:billing_entity, organization:)
          create(:billing_entity_applied_tax, tax:, billing_entity: discarded_billing_entity, organization:)
          create(:customer, organization:, billing_entity: discarded_billing_entity)
          discarded_billing_entity.discard!
        end

        it "does not return that customer" do
          expect(applicable_customer_ids).to match_array([direct_customer.id, customer_without_tax.id])
        end
      end

      context "when a customer of the billing entity is discarded" do
        before { create(:customer, organization:, deleted_at: Time.current) }

        it "does not return that customer" do
          expect(applicable_customer_ids).to match_array([direct_customer.id, customer_without_tax.id])
        end
      end
    end
  end

  describe "#destroy" do
    subject { tax.destroy! }

    let(:tax) { create(:tax) }

    context "when associated to applied_taxes" do
      context "with invoices and fees" do
        let(:invoice_status) { :finalized }
        let(:invoice) { create(:invoice, status: invoice_status) }
        let(:invoice_applied_tax) { create(:invoice_applied_tax, invoice:, tax:) }
        let(:fee) { create(:fee, invoice:) }
        let(:fee_applied_tax) { create(:fee_applied_tax, fee:, tax:) }

        before do
          invoice_applied_tax
          fee_applied_tax
        end

        context "when invoice finalized" do
          it "does not remove applied taxes" do
            subject

            expect(invoice.applied_taxes).to eq([invoice_applied_tax])
            expect(invoice_applied_tax.reload.tax).to be_nil

            expect(fee.applied_taxes).to eq([fee_applied_tax])
            expect(fee_applied_tax.reload.tax).to be_nil
          end
        end

        context "when invoice draft" do
          let(:invoice_status) { :draft }

          it "does remove applied taxes" do
            subject

            expect(invoice.applied_taxes).to be_empty
            expect { invoice_applied_tax.reload }.to raise_error(ActiveRecord::RecordNotFound)

            expect(fee.applied_taxes).to be_empty
            expect { fee_applied_tax.reload }.to raise_error(ActiveRecord::RecordNotFound)
          end
        end
      end
    end
  end
end
