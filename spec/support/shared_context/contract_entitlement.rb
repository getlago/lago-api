# frozen_string_literal: true

RSpec.shared_context "with a contract entitlement" do
  before do
    feature = create(:feature, organization: contract.organization, code: "seats")
    privilege = create(:privilege, :integer_type, organization: contract.organization, feature:, code: "max")
    entitlement = create(:entitlement, :contract, organization: contract.organization, contract:, feature:)
    create(:entitlement_value, organization: contract.organization, entitlement:, privilege:, value: "50")
  end
end
