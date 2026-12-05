# frozen_string_literal: true

RSpec.describe WalletStamp do
  subject(:wallet_stamp) { build(:wallet_stamp) }

  it { is_expected.to belong_to(:organization) }
  it { is_expected.to belong_to(:customer) }

  it { is_expected.to be_valid }

  describe "append-only" do
    let(:wallet_stamp) { create(:wallet_stamp) }

    it "refuses an update" do
      expect { wallet_stamp.update!(wallet_code: "other") }.to raise_error(ActiveRecord::ReadOnlyRecord)
    end

    it "refuses a destroy" do
      expect { wallet_stamp.destroy! }.to raise_error(ActiveRecord::ReadOnlyRecord)
    end
  end

  it "keeps a nil wallet code" do
    expect(create(:wallet_stamp, wallet_code: nil).reload.wallet_code).to be_nil
  end
end
