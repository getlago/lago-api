# frozen_string_literal: true

FactoryBot.define do
  factory :agent_free_credit_grant, class: "Agents::FreeCreditGrant" do
    registration factory: :agent_registration
    organization { registration.organization }
    storefront { registration.storefront }
    email_hash { Agents::Claim.mailbox_digest("owner@example.com") }
    amount_cents { 1_000 }
  end
end
