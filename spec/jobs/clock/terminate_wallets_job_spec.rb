# frozen_string_literal: true

require "rails_helper"

describe Clock::TerminateWalletsJob, job: true do
  before_all do
    create_default(:organization)
    create_default(:customer)
  end

  it_behaves_like "a unique job" do
    let(:job_args) { [] }
  end

  let(:to_expire_wallet) do
    create(
      :wallet,
      status: "active",
      expiration_at: Time.zone.now - 40.days
    )
  end

  let(:to_keep_active_wallet) do
    create(
      :wallet,
      status: "active",
      expiration_at: Time.zone.now + 40.days
    )
  end

  before do
    to_expire_wallet
    to_keep_active_wallet
  end

  it "terminates the expired wallets" do
    described_class.perform_now

    expect(to_expire_wallet.reload.status).to eq("terminated")
    expect(to_keep_active_wallet.reload.status).to eq("active")
  end

  context "when the organization is deactivated" do
    include_context "with self-serve enabled"

    let(:to_expire_wallet) do
      customer = create(:customer, organization: create(:organization, :deactivated))
      create(:wallet, customer:, status: "active", expiration_at: 40.days.ago)
    end

    it "keeps the expired wallet active" do
      described_class.perform_now

      expect(to_expire_wallet.reload).to be_active
    end
  end

  context "when the wallet stopped invoicing its usage on expiration after its expiration was invoiced" do
    before { create(:applied_wallet_expiration, wallet: to_expire_wallet) }

    it "enqueues its expiration, which settles its expiration invoices first" do
      described_class.perform_now

      expect(Wallets::ExpireWithInvoicingJob).to have_been_enqueued.with(to_expire_wallet)
      expect(to_expire_wallet.reload.status).to eq("active")
    end
  end

  context "when the wallet invoices its usage on expiration", :premium do
    let(:balance_cents) { 1000 }
    let(:to_expire_wallet) do
      create(
        :wallet,
        status: "active",
        expiration_at: Time.zone.now - 40.days,
        invoice_usage_on_expiration: true,
        balance_cents:,
        credits_balance: balance_cents / 100.0
      )
    end

    let(:feature_flags) { ["invoice_usage_on_wallet_expiration"] }

    before { to_expire_wallet.organization.update!(feature_flags:) }

    it "enqueues its expiration instead of terminating it inline" do
      described_class.perform_now

      expect(Wallets::ExpireWithInvoicingJob).to have_been_enqueued.with(to_expire_wallet)
      expect(to_expire_wallet.reload.status).to eq("active")
    end

    context "when the feature flag is disabled" do
      let(:feature_flags) { [] }

      it "still enqueues its expiration, which settles its expiration invoices first" do
        described_class.perform_now

        expect(Wallets::ExpireWithInvoicingJob).to have_been_enqueued.with(to_expire_wallet)
      end
    end

    context "without a premium license", premium: false do
      it "still enqueues its expiration, which settles its expiration invoices first" do
        described_class.perform_now

        expect(Wallets::ExpireWithInvoicingJob).to have_been_enqueued.with(to_expire_wallet)
      end
    end

    context "when the wallet has no credits left" do
      let(:balance_cents) { 0 }

      it "enqueues its expiration" do
        described_class.perform_now

        expect(Wallets::ExpireWithInvoicingJob).to have_been_enqueued.with(to_expire_wallet)
      end
    end
  end
end
