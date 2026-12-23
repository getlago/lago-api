# frozen_string_literal: true

FactoryBot.define do
  factory :contract_applied_tax, class: "Contract::AppliedTax" do
    contract
    tax { association(:tax, organization: contract.organization) }
    organization { contract.organization }
  end
end
