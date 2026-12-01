# frozen_string_literal: true

require "rails_helper"

RSpec.describe Plans::FlagDraftInvoicesForRefreshService do
  subject(:result) { described_class.call(plan:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:plan) { create(:plan, organization:) }
  let_it_be(:subscription) { create(:subscription, organization:, customer:, plan:) }

  let(:invoice) { create(:invoice, :draft, organization:, customer:) }

  before do
    create(:invoice_subscription, organization:, invoice:, subscription:)
  end

  it "flags the draft invoices of the plan's subscriptions for refresh" do
    expect { result }.to change { invoice.reload.ready_to_be_refreshed }.from(false).to(true)
    expect(result).to be_success
  end

  context "when the draft invoice belongs to another plan" do
    let(:other_plan) { create(:plan, organization:) }
    let(:other_subscription) { create(:subscription, organization:, customer:, plan: other_plan) }
    let(:other_invoice) { create(:invoice, :draft, organization:, customer:) }

    before do
      create(:invoice_subscription, organization:, invoice: other_invoice, subscription: other_subscription)
    end

    it "does not flag it" do
      expect(result).to be_success
      expect(invoice.reload.ready_to_be_refreshed).to be(true)
      expect(other_invoice.reload.ready_to_be_refreshed).to be(false)
    end
  end

  context "when the invoice is finalized" do
    let(:invoice) { create(:invoice, organization:, customer:, status: :finalized) }

    it "does not flag it" do
      expect(result).to be_success
      expect(invoice.reload.ready_to_be_refreshed).to be(false)
    end
  end

  context "when the draft invoice belongs to another organization" do
    let(:other_organization) { create(:organization) }
    let(:invoice) do
      create(:invoice, :draft, organization: other_organization, customer: create(:customer, organization: other_organization))
    end

    it "does not flag it" do
      expect(result).to be_success
      expect(invoice.reload.ready_to_be_refreshed).to be(false)
    end
  end

  context "when the plan is nil" do
    let(:plan) { nil }

    it "fails with plan_not_found" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.error_code).to eq("plan_not_found")
    end
  end
end
