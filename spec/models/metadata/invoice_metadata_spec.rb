# frozen_string_literal: true

require "rails_helper"

RSpec.describe Metadata::InvoiceMetadata do
  subject(:metadata) { described_class.new(attributes) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:customer) { create_default(:customer) }

  let(:invoice) { create(:invoice) }
  let(:key) { "hello" }
  let(:value) { "abcdef" }
  let(:attributes) do
    {key:, value:, invoice:, organization: invoice.organization}
  end

  it { expect(described_class::COUNT_PER_INVOICE).to eq(5) }

  describe "associations" do
    it do
      expect(subject).to belong_to(:invoice).touch(true)
      expect(subject).to belong_to(:organization)
    end
  end

  describe "validations" do
    context "when uniqueness condition is satisfied" do
      it { expect(metadata).to be_valid }
    end

    context "when key is not unique" do
      let(:old_metadata) { create(:invoice_metadata, invoice:, key: "hello") }

      before { old_metadata }

      it { expect(metadata).not_to be_valid }
    end

    context "when key length is invalid" do
      let(:key) { "hello-hello-hello-hello-hello" }

      it { expect(metadata).not_to be_valid }
    end

    context "when value length is invalid" do
      let(:value) { "a" * 141 }

      it { expect(metadata).not_to be_valid }
    end

    context "when value length is invalid but value is unchanged" do
      let(:metadata) { create(:invoice_metadata, invoice:) }

      before { metadata.update_column(:value, "a" * 141) } # rubocop:disable Rails/SkipsModelValidations

      it { expect(metadata).to be_valid }
    end
  end

  describe "normalizations" do
    let(:key) { "he\u0000llo" }
    let(:value) { "wo\u0000rld" }

    it "strips null bytes from key and value" do
      expect(metadata.key).to eq("hello")
      expect(metadata.value).to eq("world")
    end
  end
end
