# frozen_string_literal: true

require "rails_helper"

RSpec.describe Customers::UpdateTopWalletCodeService do
  subject(:result) { described_class.call(customer:) }

  let(:organization) { create(:organization, feature_flags: ["top_prio_wallet_stamping"]) }
  let(:customer) { create(:customer, organization:, top_wallet_code:) }
  let(:top_wallet_code) { nil }

  def create_wallet(code, **attrs)
    create(:wallet, customer:, organization:, code:, balance_cents: 100, ongoing_balance_cents: 100, priority: 5, **attrs)
  end

  it "sets the code of the first wallet by priority" do
    create_wallet("wallet_b", priority: 2)
    create_wallet("wallet_a", priority: 1)

    expect(result).to be_success
    expect(customer.reload.top_wallet_code).to eq("wallet_a")
  end

  context "when the flag is off" do
    let(:organization) { create(:organization) }
    let(:top_wallet_code) { "wallet_b" }

    it "leaves the code as it is" do
      create_wallet("wallet_a")

      expect(result).to be_success
      expect(customer.reload.top_wallet_code).to eq("wallet_b")
    end
  end

  context "when the customer already has a top wallet" do
    let(:top_wallet_code) { "wallet_a" }

    it "does not write to the customer when the top wallet is the same" do
      create_wallet("wallet_a")

      expect { result }.not_to change { customer.reload.updated_at }
      expect(customer.top_wallet_code).to eq("wallet_a")
    end

    [0, -5].each do |ongoing_balance_cents|
      it "switches to the next wallet when the ongoing balance is #{ongoing_balance_cents}" do
        create_wallet("wallet_a", priority: 1, ongoing_balance_cents:)
        create_wallet("wallet_b", priority: 2)

        result

        expect(customer.reload.top_wallet_code).to eq("wallet_b")
      end
    end

    it "switches to the next wallet when the top one has expired but is not terminated yet" do
      create_wallet("wallet_a", priority: 1, expiration_at: 1.minute.ago)
      create_wallet("wallet_b", priority: 2)

      result

      expect(customer.reload.top_wallet_code).to eq("wallet_b")
    end

    it "keeps a wallet whose expiration date is still ahead" do
      create_wallet("wallet_a", priority: 1, expiration_at: 1.hour.from_now)
      create_wallet("wallet_b", priority: 2)

      result

      expect(customer.reload.top_wallet_code).to eq("wallet_a")
    end

    it "clears the code when no wallet has credit left" do
      create_wallet("wallet_a", ongoing_balance_cents: 0)

      result

      expect(customer.reload.top_wallet_code).to be_nil
    end
  end

  context "when the code changed after the customer was loaded" do
    let(:top_wallet_code) { "wallet_b" }

    it "saves the code even though the loaded customer already has it" do
      create_wallet("wallet_b")
      Customer.find(customer.id).update!(top_wallet_code: "wallet_a")

      expect { result }.to change { Customer.find(customer.id).top_wallet_code }.from("wallet_a").to("wallet_b")
    end
  end

  context "when the first wallet has credit again" do
    let(:top_wallet_code) { "wallet_b" }

    it "switches back to it" do
      create_wallet("wallet_a", priority: 1)
      create_wallet("wallet_b", priority: 2)

      result

      expect(customer.reload.top_wallet_code).to eq("wallet_a")
    end
  end

  it "skips wallets without a code or limited to fee types or billable metrics" do
    no_code = create_wallet("no_code", priority: 1)
    Wallet.where(id: no_code.id).update_all(code: nil) # rubocop:disable Rails/SkipsModelValidations
    create_wallet("fee_type", priority: 2, allowed_fee_types: ["subscription"])
    create(:wallet_target, wallet: create_wallet("metric", priority: 3), organization:)
    create_wallet("wallet_a", priority: 4)

    result

    expect(customer.reload.top_wallet_code).to eq("wallet_a")
  end

  it "ignores the wallets of another customer" do
    other = create(:customer, organization:)
    create(:wallet, customer: other, organization:, code: "other", ongoing_balance_cents: 100)

    result

    expect(customer.reload.top_wallet_code).to be_nil
  end
end
