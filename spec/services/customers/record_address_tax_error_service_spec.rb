# frozen_string_literal: true

require "rails_helper"

RSpec.describe Customers::RecordAddressTaxErrorService do
  subject(:result) { described_class.call(customer:, address:, error:, message: "customer.country: Invalid value") }

  let(:customer) { create(:customer, city: "Paris") }
  let(:address) { customer.slice(*Customer::ADDRESS_FIELDS) }
  let(:error) { StandardError.new("refused") }

  it "records one tax error with the message" do
    expect(result).to be_success
    expect(result.error_detail).to eq(customer.error_details.tax_error.sole)
    expect(result.error_detail.organization).to eq(customer.organization)
    expect(result.error_detail.details).to eq(
      "tax_error" => "customer.country: Invalid value",
      "error" => error.inspect.to_json
    )
  end

  context "when the address was changed in the database" do
    before do
      address
      Customer.find(customer.id).update!(city: "Lyon")
    end

    it "records nothing" do
      expect(result).to be_success
      expect(result.error_detail).to be_nil
      expect(customer.error_details.count).to eq(0)
    end
  end
end
