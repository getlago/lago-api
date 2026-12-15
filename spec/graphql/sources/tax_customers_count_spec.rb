# frozen_string_literal: true

require "rails_helper"

RSpec.describe Sources::TaxCustomersCount do
  subject(:counts) { described_class.new(organization_id).fetch(tax_ids) }

  let(:organization) { create(:organization) }
  let(:organization_id) { organization.id }
  let(:tax) { create(:tax, organization:) }
  let(:billing_entity_tax) { create(:tax, :applied_to_billing_entity, organization:) }
  let(:unused_tax) { create(:tax, organization:) }
  let(:tax_ids) { [billing_entity_tax.id, unused_tax.id, tax.id] }
  let(:linked_customers) { create_list(:customer, 2, organization:) }

  before do
    linked_customers.each do |customer|
      create(:customer_applied_tax, customer:, tax:, organization:)
    end
    # Default billing entity customer without own tax: counted for the billing entity tax.
    create(:customer, organization:, billing_entity: organization.default_billing_entity)
  end

  describe "#fetch" do
    it "returns the count of each tax in input order, zero for a tax without customers" do
      # billing entity tax: 1 customer without own tax; unused tax: none; tax: 2 direct links
      expect(counts).to eq([1, 0, 2])
    end

    context "with an unknown tax id" do
      let(:tax_ids) { [tax.id, SecureRandom.uuid] }

      it "returns zero for it" do
        expect(counts).to eq([2, 0])
      end
    end

    context "when a linked customer is discarded" do
      let(:tax_ids) { [tax.id] }

      before { linked_customers.first.discard! }

      it "does not count it" do
        # 2 direct links - 1 discarded customer
        expect(counts).to eq([1])
      end
    end

    context "when loaded for another organization" do
      let(:organization_id) { create(:organization).id }
      let(:tax_ids) { [tax.id] }

      it "does not count the customers of the tax's organization" do
        expect(counts).to eq([0])
      end
    end
  end
end
