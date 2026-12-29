# frozen_string_literal: true

require "rails_helper"

RSpec.describe Plans::FlagDraftInvoicesForRefreshService do
  subject(:result) { described_class.call(plan:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:plan) { create(:plan, organization:) }
  let_it_be(:subscription) { create(:subscription, organization:, customer:, plan:) }

  let(:invoice) { create(:invoice, :draft, organization:, customer:, updated_at: 1.day.ago) }

  before do
    create(:invoice_subscription, organization:, invoice:, subscription:)
  end

  def invoice_updates
    statements = []
    subscriber = ->(*, payload) { statements << payload[:sql] if payload[:sql].start_with?("UPDATE \"invoices\"") }
    ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") { yield }
    statements
  end

  it "flags the draft invoices of the plan's subscriptions without touching updated_at" do
    expect { result }.to change { invoice.reload.ready_to_be_refreshed }.from(false).to(true)
      .and not_change { invoice.reload.updated_at }
    expect(result).to be_success
  end

  it "flags a consolidated draft invoice shared with subscriptions of other plans" do
    other_subscription = create(:subscription, organization:, customer:, plan: create(:plan, organization:))
    create(:invoice_subscription, organization:, invoice:, subscription: other_subscription)

    expect { result }.to change { invoice.reload.ready_to_be_refreshed }.to(true)
  end

  context "when the subscription is terminated" do
    let(:terminated_subscription) { create(:subscription, :terminated, organization:, customer:, plan:) }
    let(:terminated_invoice) { create(:invoice, :draft, organization:, customer:) }

    before { create(:invoice_subscription, organization:, invoice: terminated_invoice, subscription: terminated_subscription) }

    it "still flags its draft invoices" do
      expect { result }.to change { terminated_invoice.reload.ready_to_be_refreshed }.to(true)
    end
  end

  context "with more drafts than the batch size" do
    let(:second_invoice) { create(:invoice, :draft, organization:, customer:) }
    let(:third_invoice) { create(:invoice, :draft, organization:, customer:) }

    before do
      stub_const("#{described_class}::BATCH_SIZE", 1)
      create(:invoice_subscription, organization:, invoice: second_invoice, subscription:)
      create(:invoice_subscription, organization:, invoice: third_invoice, subscription:)

      other_subscription = create(:subscription, organization:, customer:, plan: create(:plan, organization:))
      create(:invoice_subscription, organization:, invoice: create(:invoice, :draft, organization:, customer:), subscription: other_subscription)
    end

    it "flags all of them, one UPDATE per batch of the plan's drafts only" do
      expect(invoice_updates { result }.size).to eq(3)
      expect([invoice, second_invoice, third_invoice].map { it.reload.ready_to_be_refreshed }).to all(be(true))
    end
  end

  context "when the draft invoice is already flagged" do
    before { invoice.update!(ready_to_be_refreshed: true) }

    # A refresh in progress clears the flag in its own transaction: skipping drafts read as flagged
    # would miss it, so they are written again.
    it "writes it again" do
      expect(invoice_updates { result }.size).to eq(1)
      expect(invoice.reload.ready_to_be_refreshed).to be(true)
    end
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
