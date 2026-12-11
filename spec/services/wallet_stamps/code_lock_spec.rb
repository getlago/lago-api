# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::CodeLock do
  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:scopes) { [] }

  before do
    allow(Customers::LockService).to receive(:call!).and_wrap_original do |original, **kwargs, &block|
      scopes << kwargs[:scope]
      original.call(**kwargs, &block)
    end
  end

  def locked_value
    described_class.call(customer:) { |stamps| stamps }
  end

  context "when the customer has no stamps" do
    it "yields false and takes no lock" do
      expect(locked_value).to be(false)
      expect(scopes).to be_empty
    end
  end

  context "when the customer has only stamps for no wallet" do
    before { create(:wallet_stamp, customer:, wallet_code: nil) }

    it "yields false and takes no lock" do
      expect(locked_value).to be(false)
      expect(scopes).to be_empty
    end
  end

  context "when the customer has a stamp for a wallet code" do
    before { create(:wallet_stamp, customer:, wallet_code: "wallet_a") }

    it "yields true under the lock" do
      expect(locked_value).to be(true)
      expect(scopes).to eq([:wallet_stamp])
    end
  end

  context "when the organization has the flag" do
    before { Organization.where(id: organization.id).update_all(feature_flags: ["top_prio_wallet_stamping"]) } # rubocop:disable Rails/SkipsModelValidations

    it "yields true under the lock without stamps" do
      customer.reload

      expect(locked_value).to be(true)
      expect(scopes).to eq([:wallet_stamp])
    end
  end
end
