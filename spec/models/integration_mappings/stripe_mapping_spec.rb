# frozen_string_literal: true

require "rails_helper"

RSpec.describe IntegrationMappings::StripeMapping do
  subject(:mapping) { build(:stripe_mapping, mappable_type:) }

  let(:mappable_type) { "Product" }

  describe "validations" do
    describe "mappable_type validation" do
      it "accepts a product" do
        expect(mapping).to be_valid
      end

      (IntegrationMappings::BaseMapping::MAPPABLE_TYPES.map(&:to_s) - %w[Product]).each do |refused_type|
        context "with a #{refused_type}" do
          let(:mappable_type) { refused_type }

          it "is refused" do
            expect(mapping).not_to be_valid
            expect(mapping.errors.where(:mappable_type, :inclusion)).to be_present
          end
        end
      end
    end
  end
end
