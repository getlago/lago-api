# frozen_string_literal: true

require "rails_helper"

RSpec.describe Api::V1::WalletsController do
  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:customer) { create(:customer, organization:, currency: "EUR") }
  let(:plan) { create(:plan, organization:) }
  let(:subscription) { create(:subscription, customer:) }
  let(:expiration_at) { (Time.current + 1.year).iso8601 }
  let(:section_1) { create(:invoice_custom_section, organization:, code: "section_code_1") }
  let(:payment_method) { create(:payment_method, organization:, customer:) }

  before { subscription }

  describe "POST /api/v1/wallets" do
    it_behaves_like "a wallet create endpoint" do
      subject do
        post_with_token(organization, "/api/v1/wallets", {wallet: create_params})
      end

      context "when params[:external_customer_id] is empty" do
        it "returns a validation error" do
          create_params.delete(:external_customer_id)

          subject
          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:error_details][:customer]).to eq ["customer_not_found"]
        end
      end

      context "when recurring transaction rules are requested without Premium" do
        let(:create_params) do
          super().merge(recurring_transaction_rules: [
            {trigger: "threshold", method: "fixed", threshold_credits: "1", paid_credits: "10"}
          ])
        end

        it "creates the wallet and ignores the recurring transaction rules" do
          expect { subject }.to change(Wallet, :count).by(1)

          expect(response).to have_http_status(:success)
          expect(Wallet.find(json[:wallet][:lago_id]).recurring_transaction_rules).to be_empty
        end
      end
    end

    it_behaves_like "a wallet create endpoint with billing_entity_id" do
      subject do
        post_with_token(organization, "/api/v1/wallets", {wallet: create_params})
      end
    end
  end

  describe "PUT /api/v1/wallets/:id" do
    it_behaves_like "a wallet update endpoint" do
      subject do
        put_with_token(
          organization,
          "/api/v1/wallets/#{id}",
          {wallet: update_params}
        )
      end

      let(:id) { wallet.id }

      context "when recurring transaction rules are requested without Premium" do
        let(:update_params) do
          super().merge(recurring_transaction_rules: [
            {trigger: "threshold", method: "fixed", threshold_credits: "1", paid_credits: "10"}
          ])
        end

        it "updates the wallet and ignores the recurring transaction rules" do
          subject

          expect(response).to have_http_status(:success)
          expect(wallet.reload.name).to eq("wallet1")
          expect(wallet.recurring_transaction_rules).to be_empty
        end
      end
    end
  end

  describe "PUT /api/v1/wallets/:id with top_prio_wallet_stamping" do
    subject { put_with_token(organization, "/api/v1/wallets/#{wallet.id}", {wallet: wallet_params}) }

    let(:wallet) { create(:wallet, customer:, code: "wallet_a") }
    let(:wallet_params) { {code: "wallet_b"} }

    before do
      Organization.where(id: organization.id).update_all(feature_flags: ["top_prio_wallet_stamping"]) # rubocop:disable Rails/SkipsModelValidations
    end

    it "refuses a different code" do
      subject

      expect(response).to have_http_status(:unprocessable_content)
      expect(json[:error_details][:code]).to eq(["value_cannot_be_changed"])
      expect(json[:code]).to eq("validation_errors")
      expect(wallet.reload.code).to eq("wallet_a")
      expect(customer.reload).not_to be_awaiting_wallet_refresh
    end

    context "with the same code" do
      let(:wallet_params) { {code: "wallet_a", name: "Renamed"} }

      it "updates the wallet" do
        subject

        expect(response).to have_http_status(:success)
        expect(wallet.reload).to have_attributes(code: "wallet_a", name: "Renamed")
      end
    end

    context "without code" do
      let(:wallet_params) { {name: "Renamed"} }

      it "updates the wallet" do
        subject

        expect(response).to have_http_status(:success)
        expect(wallet.reload).to have_attributes(code: "wallet_a", name: "Renamed")
      end
    end

    context "when the organization does not have the flag" do
      before { Organization.where(id: organization.id).update_all(feature_flags: []) } # rubocop:disable Rails/SkipsModelValidations

      it "changes the code" do
        subject

        expect(response).to have_http_status(:success)
        expect(wallet.reload.code).to eq("wallet_b")
      end
    end
  end

  describe "GET /api/v1/wallets/:id" do
    it_behaves_like "a wallet show endpoint" do
      subject { get_with_token(organization, "/api/v1/wallets/#{id}") }

      let(:id) { wallet.id }
    end
  end

  describe "DELETE /api/v1/wallets/:id" do
    it_behaves_like "a wallet terminate endpoint" do
      subject { delete_with_token(organization, "/api/v1/wallets/#{id}") }

      let(:organization) { create(:organization) }
      let(:customer) { create(:customer, organization:, currency: "EUR") }

      let(:id) { wallet.id }
    end
  end

  describe "GET /api/v1/wallets" do
    it_behaves_like "a wallet index endpoint" do
      subject do
        get_with_token(organization, "/api/v1/wallets?external_customer_id=#{external_id}", params)
      end

      let(:organization) { create(:organization) }
      let(:customer) { create(:customer, organization:, currency: "EUR") }

      context "when external_customer_id does not belong to the current organization" do
        let(:other_org_customer) { create(:customer) }
        let(:external_id) { other_org_customer.external_id }

        it "returns a not found error" do
          subject
          expect(response).to have_http_status(:not_found)
        end
      end
    end

    context "when filtering by billing_entity_codes" do
      let(:billing_entity_eu) { create(:billing_entity, organization:, code: "EU") }
      let(:billing_entity_us) { create(:billing_entity, organization:, code: "US") }
      let(:wallet_eu) { create(:wallet, customer:, billing_entity: billing_entity_eu) }
      let(:wallet_us) { create(:wallet, customer:, billing_entity: billing_entity_us) }

      before do
        wallet_eu
        wallet_us
      end

      it "returns only wallets under the requested billing entity" do
        get_with_token(organization, "/api/v1/wallets?billing_entity_codes[]=EU")

        expect(response).to have_http_status(:success)
        expect(json[:wallets].map { |w| w[:lago_id] }).to contain_exactly(wallet_eu.id)
      end

      context "when filtering by multiple billing_entity_codes" do
        it "returns wallets matching any of the provided codes" do
          get_with_token(organization, "/api/v1/wallets?billing_entity_codes[]=EU&billing_entity_codes[]=US")

          expect(response).to have_http_status(:success)
          expect(json[:wallets].map { |w| w[:lago_id] }).to contain_exactly(wallet_eu.id, wallet_us.id)
        end
      end

      context "when one of the billing_entity_codes is unknown" do
        it "returns a not found error" do
          get_with_token(organization, "/api/v1/wallets?billing_entity_codes[]=EU&billing_entity_codes[]=BOGUS")

          expect(response).to be_not_found_error("billing_entity")
        end
      end
    end
  end
end
