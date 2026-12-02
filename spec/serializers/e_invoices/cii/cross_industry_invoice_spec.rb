# frozen_string_literal: true

require "rails_helper"

RSpec.describe EInvoices::Cii::CrossIndustryInvoice do
  subject do
    xml_document(:cii) do |xml|
      described_class.serialize(xml:, test:) do
      end
    end
  end

  let(:test) { false }

  describe ".serialize" do
    it { is_expected.not_to be_nil }

    it "contains section name as comment" do
      expect(subject).to contains_xml_comment("Exchange Document Context")
    end

    context "with ExchangedDocumentContext tag" do
      it "have the document schema version number" do
        expect(subject).to contains_xml_node(
          "//rsm:ExchangedDocumentContext/ram:GuidelineSpecifiedDocumentContextParameter/ram:ID"
        ).with_value("urn:cen.eu:en16931:2017")
      end

      it "has no test indicator" do
        expect(subject).not_to contains_xml_node("//rsm:ExchangedDocumentContext/ram:TestIndicator")
      end
    end

    context "when the document is a test" do
      let(:test) { true }

      it "flags the document as a test" do
        expect(subject).to contains_xml_node(
          "//rsm:ExchangedDocumentContext/ram:TestIndicator/udt:Indicator"
        ).with_value("true")
      end

      it "declares the Factur-X EXTENDED profile, the only one that allows the test indicator" do
        expect(subject).to contains_xml_node(
          "//rsm:ExchangedDocumentContext/ram:GuidelineSpecifiedDocumentContextParameter/ram:ID"
        ).with_value("urn:cen.eu:en16931:2017#conformant#urn:factur-x.eu:1p0:extended")
      end

      it "puts the test indicator first in the context, as the schema orders it" do
        expect(subject.at_xpath("//rsm:ExchangedDocumentContext").element_children.map(&:name))
          .to eq(%w[TestIndicator GuidelineSpecifiedDocumentContextParameter])
      end
    end
  end
end
