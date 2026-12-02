# frozen_string_literal: true

module EInvoices
  module Cii
    class CrossIndustryInvoice < BaseSerializer
      EN16931_GUIDELINE = "urn:cen.eu:en16931:2017"
      # Only the Factur-X EXTENDED profile allows the TestIndicator flag
      EXTENDED_GUIDELINE = "#{EN16931_GUIDELINE}#conformant#urn:factur-x.eu:1p0:extended".freeze

      def initialize(xml:, test: false)
        super(xml:)

        @test = test
      end

      def serialize
        xml["rsm"].CrossIndustryInvoice(ROOT_NAMESPACES) do
          xml.comment "Exchange Document Context"
          xml["rsm"].ExchangedDocumentContext do
            if test
              xml["ram"].TestIndicator do
                xml["udt"].Indicator true
              end
            end

            xml["ram"].GuidelineSpecifiedDocumentContextParameter do
              xml["ram"].ID(test ? EXTENDED_GUIDELINE : EN16931_GUIDELINE)
            end
          end

          yield
        end
      end

      private

      attr_reader :test
    end
  end
end
