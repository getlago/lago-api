# frozen_string_literal: true

require "rails_helper"

RSpec.describe IntegrationCollectionMappings::StripeCollectionMapping do
  subject(:mapping) { build(:stripe_collection_mapping, mapping_type:) }

  accepted_types = %i[prepaid_credit coupon credit_note]

  describe "validations" do
    describe "mapping_type validation" do
      accepted_types.each do |accepted_type|
        context "with a #{accepted_type} mapping" do
          let(:mapping_type) { accepted_type }

          it "is accepted" do
            expect(mapping).to be_valid
          end
        end
      end

      (IntegrationCollectionMappings::BaseCollectionMapping::MAPPING_TYPES - accepted_types).each do |refused_type|
        context "with a #{refused_type} mapping" do
          let(:mapping_type) { refused_type }

          it "is refused" do
            expect(mapping).not_to be_valid
            expect(mapping.errors.where(:mapping_type, :inclusion)).to be_present
          end
        end
      end
    end
  end
end
