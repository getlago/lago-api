# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviderCustomers::StripeSyncFundingInstructionsJob do
  subject(:stripe_sync_funding_instructions_job) { described_class }

  let(:stripe_customer) { create(:stripe_customer) }

  it "calls the funding instructions sync service" do
    allow(PaymentProviderCustomers::Stripe::SyncFundingInstructionsService).to receive(:call)
      .and_return(PaymentProviderCustomers::Stripe::SyncFundingInstructionsService::Result.new)

    stripe_sync_funding_instructions_job.perform_now(stripe_customer)

    expect(PaymentProviderCustomers::Stripe::SyncFundingInstructionsService).to have_received(:call).with(stripe_customer)
  end

  context "when the customer's funding instructions lock is held" do
    let(:customer) { create(:customer, currency: "USD") }
    let(:payment_provider) { create(:stripe_provider, organization: customer.organization) }
    let(:stripe_customer) do
      create(:stripe_customer, customer:, payment_provider:, provider_payment_methods: %w[customer_balance])
    end
    let(:funding_instructions) { instance_double("FundingInstructions") }

    before do
      # the section already exists, so only the lock keeps the job from attaching it
      create(:invoice_custom_section, :system_generated, organization: customer.organization, code: "funding_instructions_#{customer.id}")

      allow(::Stripe::Customer).to receive(:create_funding_instructions).and_return(funding_instructions)
      allow(Customers::LockService).to receive(:call).and_raise(BaseLockService::FailedToAcquireLock)
    end

    it "retries the sync without attaching the section" do
      expect { stripe_sync_funding_instructions_job.perform_now(stripe_customer) }
        .to have_enqueued_job(described_class).with(stripe_customer)
        .and not_change(Customer::AppliedInvoiceCustomSection, :count)
      expect(::Stripe::Customer).to have_received(:create_funding_instructions)
      expect(customer.system_generated_invoice_custom_sections).to be_empty
    end
  end
end
