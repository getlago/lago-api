# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::MoneyhashService do
  include_context "with mocked security logger"

  let_it_be(:organization) { create(:organization) }
  let(:moneyhash_provider) { create(:moneyhash_provider, organization:) }
  let(:customer) { create(:customer, organization:) }
  let(:moneyhash_customer) { create(:moneyhash_customer, customer:) }

  describe "#create_or_update" do
    let(:webhook_signature_response) { JSON.parse(File.read(Rails.root.join("spec/fixtures/moneyhash/webhook_signature_response.json"))) }

    before do
      allow_any_instance_of(LagoHttpClient::Client).to receive(:get).and_return(webhook_signature_response) # rubocop:disable RSpec/AnyInstance
    end

    it "creates a new moneyhash provider with the webhook signature key" do
      result = described_class.new.create_or_update(organization:, code: "test_code", name: "test_name", flow_id: "test_flow_id")
      expect(result).to be_success
      expect(result.moneyhash_provider).to be_a(PaymentProviders::MoneyhashProvider)
      expect(result.moneyhash_provider.signature_key).to eq(webhook_signature_response.dig("data", "webhook_signature_secret"))
      expect(result.moneyhash_provider.code).to eq("test_code")
      expect(result.moneyhash_provider.name).to eq("test_name")
      expect(result.moneyhash_provider.flow_id).to eq("test_flow_id")
    end

    it_behaves_like "produces a security log", "integration.created" do
      before { described_class.new.create_or_update(organization:, code: "test_code", name: "test_name", flow_id: "test_flow_id") }
    end

    it_behaves_like "refused on a shadow organization", PaymentProviders::MoneyhashProvider do
      subject { described_class.new.create_or_update(organization:, code: "test_code", name: "test_name", flow_id: "test_flow_id") }
    end

    it "updates the existing moneyhash provider but leaves the signature key unchanged" do
      moneyhash_provider.update!(signature_key: "same_signature_key")
      result = described_class.new.create_or_update(organization:, code: moneyhash_provider.code, name: "updated_name", flow_id: "updated_flow_id")
      expect(result).to be_success
      expect(result.moneyhash_provider).to be_a(PaymentProviders::MoneyhashProvider)
      expect(result.moneyhash_provider.signature_key).to eq("same_signature_key")
      expect(result.moneyhash_provider.code).to eq(moneyhash_provider.code)
      expect(result.moneyhash_provider.name).to eq("updated_name")
      expect(result.moneyhash_provider.flow_id).to eq("updated_flow_id")
    end

    it "updates the payment provider code of its customers when the code changes" do
      customer = create(:customer, organization:, payment_provider: "moneyhash", payment_provider_code: moneyhash_provider.code, updated_at: 1.day.ago)
      create(:moneyhash_customer, customer:, payment_provider: moneyhash_provider)

      freeze_time do
        result = described_class.new.create_or_update(organization:, id: moneyhash_provider.id, code: "new_code")

        expect(result).to be_success
        expect(customer.reload).to have_attributes(payment_provider_code: "new_code", updated_at: Time.current)
      end
    end

    it "keeps the api key when the masked value is sent back" do
      moneyhash_provider.update!(signature_key: "same_signature_key")
      api_key = moneyhash_provider.api_key

      result = described_class.new.create_or_update(organization:, code: moneyhash_provider.code, api_key: "••••••••…#{api_key[-3..]}")

      expect(result).to be_success
      expect(result.moneyhash_provider.reload.api_key).to eq(api_key)
    end

    it "updates the api key when a new value is sent" do
      moneyhash_provider.update!(signature_key: "same_signature_key")

      result = described_class.new.create_or_update(organization:, code: moneyhash_provider.code, api_key: "new_api_key")

      expect(result).to be_success
      expect(result.moneyhash_provider.reload.api_key).to eq("new_api_key")
    end

    it_behaves_like "produces a security log", "integration.updated" do
      before do
        moneyhash_provider.update!(signature_key: "same_signature_key")
        described_class.new.create_or_update(organization:, code: moneyhash_provider.code, name: "updated_name", flow_id: "updated_flow_id")
      end
    end
    context "with a sandbox organization" do
      let_it_be(:sandbox) { create(:organization, :sandbox) }

      it "refuses it before calling Moneyhash, as its test credentials cannot be told from live ones" do
        allow(LagoHttpClient::Client).to receive(:new).and_call_original
        result = described_class.new.create_or_update(organization: sandbox, code: "test_code", name: "test_name", flow_id: "test_flow_id")

        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("payment_provider_unavailable_in_sandbox")
        expect(sandbox.payment_providers).to be_empty
        expect(LagoHttpClient::Client).not_to have_received(:new)
      end
    end

    it "fetches the signature key before locking the organization, outside its transaction" do
      locked = false
      called_while_locked = nil
      outer_transactions = ApplicationRecord.connection.open_transactions
      transactions_during_fetch = nil
      allow(Organizations::SandboxLockService).to receive(:call!).and_wrap_original do |original, **kwargs|
        locked = true
        original.call(**kwargs)
      end
      allow_any_instance_of(LagoHttpClient::Client).to receive(:get) do # rubocop:disable RSpec/AnyInstance
        called_while_locked = locked
        transactions_during_fetch = ApplicationRecord.connection.open_transactions
        webhook_signature_response
      end

      expect(described_class.new.create_or_update(organization:, code: "test_code", name: "test_name", flow_id: "test_flow_id")).to be_success
      expect(called_while_locked).to be(false)
      expect(transactions_during_fetch).to eq(outer_transactions)
    end
  end
end
