# frozen_string_literal: true

# Must be nested in "an integration payload", with its `build_expected_payload` and a `payload` subject.
RSpec.shared_examples "a payload with the xero tax type" do
  let(:tax) { create(:tax, organization:) }
  let(:other_tax) { create(:tax, organization:) }
  let(:document_fees) { [add_on_fee, billable_metric_fee, minimum_commitment_fee, subscription_fee, fixed_charge_fee] }
  let(:lines) { payload.first["fees"] }
  let(:post_tax_lines) { lines.select { |line| ["Prepaid credit", "Credit note"].include?(line["description"]) } }
  let(:tax_types) { (lines - post_tax_lines).map { |line| line["tax_type"] } }
  let(:lines_without_tax_type) { lines.map { |line| line.except("tax_type") } }

  let(:organization_tax_type) { "INPUT2" }
  let(:billing_entity_tax_type) { "OUTPUT2" }

  before do
    document_fees.each { |fee| create(:fee_applied_tax, fee:, tax:) }
    create(:xero_mapping, integration:, mappable: tax, settings: {external_id: organization_tax_type}) if organization_tax_type
    create(:xero_mapping, integration:, mappable: tax, billing_entity:, settings: {external_id: billing_entity_tax_type}) if billing_entity_tax_type
  end

  it "sends the billing entity tax type on every line but the post-tax credits, without changing the rest" do
    expect(tax_types).to be_present.and all(eq("OUTPUT2"))
    expect(post_tax_lines).to all(satisfy { |line| !line.key?("tax_type") })
    expect(lines_without_tax_type).to match(build_expected_payload(default_mapping_codes).first["fees"])
  end

  context "when only the organization maps the tax" do
    let(:billing_entity_tax_type) { nil }

    it "sends the organization tax type on every line" do
      expect(tax_types).to be_present.and all(eq("INPUT2"))
    end
  end

  context "when the tax is not mapped" do
    let(:organization_tax_type) { nil }
    let(:billing_entity_tax_type) { nil }

    before { create(:xero_mapping, integration:, mappable: other_tax, settings: {external_id: "OUTPUT2"}) }

    it "sends no tax type" do
      expect(lines).to be_present.and all(satisfy { |line| !line.key?("tax_type") })
    end
  end

  context "when the fees have different taxes" do
    before { subscription_fee.applied_taxes.first.update!(tax: other_tax) }

    it "sends no tax type" do
      expect(lines).to be_present.and all(satisfy { |line| !line.key?("tax_type") })
    end
  end

  context "when a fee has several taxes" do
    before { create(:fee_applied_tax, fee: subscription_fee, tax: other_tax) }

    it "sends no tax type" do
      expect(lines).to be_present.and all(satisfy { |line| !line.key?("tax_type") })
    end
  end

  context "when a billed fee has no tax" do
    before { subscription_fee.applied_taxes.destroy_all }

    it "sends no tax type" do
      expect(lines).to be_present.and all(satisfy { |line| !line.key?("tax_type") })
    end
  end

  context "when the taxes come from a tax provider" do
    before { Fee::AppliedTax.where(fee: document_fees).update_all(tax_id: nil) } # rubocop:disable Rails/SkipsModelValidations

    it "sends no tax type" do
      expect(lines).to be_present.and all(satisfy { |line| !line.key?("tax_type") })
    end
  end
end
