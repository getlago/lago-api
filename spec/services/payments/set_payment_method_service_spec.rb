# frozen_string_literal: true

require "rails_helper"

RSpec.describe Payments::SetPaymentMethodService do
  subject(:result) { described_class.call(payment:, provider_payment_method_id:, setup_future_usage:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:stripe_provider) { create(:stripe_provider, organization:) }
  let(:stripe_customer) do
    create(:stripe_customer, customer:, payment_provider: stripe_provider, provider_payment_methods: %w[card sepa_debit])
  end
  let(:invoice) { create(:invoice, customer:, organization:) }
  let(:payment) do
    create(
      :payment,
      payable: invoice,
      customer:,
      organization:,
      payment_provider: stripe_provider,
      payment_provider_customer: stripe_customer
    )
  end
  let(:provider_payment_method_id) { "pm_001" }
  let(:setup_future_usage) { "off_session" }
  let(:stripe_payment_method_body) { get_stripe_fixtures("retrieve_payment_method_response.json") }
  let(:stripe_request) { stub_request(:get, %r{/v1/payment_methods/#{provider_payment_method_id}}) }
  let(:card_details) do
    # retrieve_payment_method_response.json
    {"type" => "card", "brand" => "visa", "last4" => "4242", "expiration_month" => 12, "expiration_year" => 2028}
  end

  before do
    stripe_request.and_return(status: 200, body: stripe_payment_method_body)
  end

  it "stores the payment method data on the payment" do
    expect(result).to be_success
    expect(result.payment).to eq(payment)
    expect(payment.reload.provider_payment_method_id).to eq(provider_payment_method_id)
    expect(payment.provider_payment_method_data).to eq(card_details)
  end

  context "with a customer payment method saved with the provider customer" do
    let(:payment_method) do
      create(
        :payment_method,
        organization:,
        customer:,
        payment_provider_customer: stripe_customer,
        provider_method_id: provider_payment_method_id,
        details: {}
      )
    end

    before { payment_method }

    it "attaches the payment method and updates its details" do
      expect { result }.not_to change(PaymentMethod, :count)

      expect(payment.reload.payment_method).to eq(payment_method)
      expect(payment_method.reload.details).to eq(card_details)
    end

    context "when the payment intent was not set up for off-session use" do
      let(:setup_future_usage) { "on_session" }

      it "attaches the payment method and updates its details" do
        expect { result }.not_to change(PaymentMethod, :count)

        expect(payment.reload.payment_method).to eq(payment_method)
        expect(payment_method.reload.details).to eq(card_details)
      end
    end

    context "when the job was enqueued without setup_future_usage" do
      subject(:result) { described_class.call(payment:, provider_payment_method_id:) }

      it "attaches the payment method and updates its details" do
        expect { result }.not_to change(PaymentMethod, :count)

        expect(payment.reload.payment_method).to eq(payment_method)
        expect(payment_method.reload.details).to eq(card_details)
      end
    end

    context "when retrieving the method data from Stripe fails" do
      before do
        allow(Payments::SetPaymentMethodDataService)
          .to receive(:call!)
          .and_raise(Stripe::APIConnectionError.new("Connection refused"))
      end

      it "keeps the payment method attached" do
        expect { result }.to raise_error(Stripe::APIConnectionError)

        expect(payment.reload.payment_method).to eq(payment_method)
      end
    end
  end

  context "with a customer payment method saved without a provider customer" do
    let(:payment_method) do
      create(
        :payment_method,
        organization:,
        customer:,
        payment_provider: stripe_provider,
        payment_provider_customer: nil,
        provider_method_id: provider_payment_method_id
      )
    end

    before { payment_method }

    it "attaches the payment method without creating another one" do
      expect { result }.not_to change(PaymentMethod, :count)

      expect(payment.reload.payment_method).to eq(payment_method)
    end

    context "when the payment has no provider customer" do
      let(:payment) do
        create(
          :payment,
          payable: invoice,
          customer:,
          organization:,
          payment_provider: stripe_provider,
          payment_provider_customer: nil
        )
      end

      it "attaches the payment method without creating another one" do
        expect { result }.not_to change(PaymentMethod, :count)

        expect(result).to be_success
        expect(payment.reload.payment_method).to eq(payment_method)
        expect(payment_method.reload.details).to eq(card_details)
      end
    end
  end

  context "with two customer payment methods with the same provider method id" do
    let(:older_payment_method) do
      travel_to(2.days.ago) do
        create(
          :payment_method,
          organization:,
          customer:,
          payment_provider: stripe_provider,
          payment_provider_customer: nil,
          provider_method_id: provider_payment_method_id,
          is_default: false
        )
      end
    end
    let(:newer_payment_method) do
      travel_to(1.day.ago) do
        create(
          :payment_method,
          organization:,
          customer:,
          payment_provider_customer: stripe_customer,
          provider_method_id: provider_payment_method_id,
          is_default: false
        )
      end
    end

    before do
      newer_payment_method
      older_payment_method
    end

    it "attaches the oldest one" do
      expect { result }.not_to change(PaymentMethod, :count)

      expect(payment.reload.payment_method).to eq(older_payment_method)
    end
  end

  context "with a payment method of another customer with the same provider method id" do
    let(:other_payment_method) do
      create(
        :payment_method,
        organization:,
        customer: create(:customer, organization:),
        payment_provider: stripe_provider,
        payment_provider_customer: nil,
        provider_method_id: provider_payment_method_id
      )
    end

    before { other_payment_method }

    it "creates a payment method for the payment customer and attaches it" do
      expect { result }.to change(PaymentMethod, :count).by(1)

      expect(payment.reload.payment_method).not_to eq(other_payment_method)
      expect(payment.payment_method).to have_attributes(customer:, provider_method_id: provider_payment_method_id)
    end
  end

  context "with a deleted customer payment method with the same provider method id" do
    let(:deleted_payment_method) do
      create(
        :payment_method,
        organization:,
        customer:,
        payment_provider_customer: stripe_customer,
        provider_method_id: provider_payment_method_id,
        deleted_at: Time.current
      )
    end

    before { deleted_payment_method }

    it "creates a new payment method and attaches it" do
      expect { result }.to change(PaymentMethod, :count).by(1)

      expect(payment.reload.payment_method).not_to eq(deleted_payment_method)
      expect(payment.payment_method).to have_attributes(customer:, provider_method_id: provider_payment_method_id, deleted_at: nil)
    end
  end

  context "without a customer payment method" do
    it "creates the payment method as the default and attaches it" do
      expect { result }.to change(PaymentMethod, :count).by(1)

      payment_method = payment.reload.payment_method
      expect(payment_method).to have_attributes(
        customer:,
        payment_provider_customer: stripe_customer,
        payment_provider_id: stripe_provider.id,
        provider_method_id: provider_payment_method_id,
        provider_method_type: "card",
        is_default: true
      )
      expect(payment_method.details).to eq(card_details)
    end

    context "when the customer already has a default payment method" do
      let(:default_payment_method) do
        create(:payment_method, organization:, customer:, payment_provider_customer: stripe_customer, provider_method_id: "pm_default")
      end

      before { default_payment_method }

      it "creates the payment method without changing the default" do
        expect { result }.to change(PaymentMethod, :count).by(1)

        expect(payment.reload.payment_method.is_default).to be(false)
        expect(default_payment_method.reload.is_default).to be(true)
      end
    end

    context "when the payment method used is a SEPA debit" do
      let(:stripe_payment_method_body) do
        get_stripe_fixtures("retrieve_payment_method_response.json") do |h|
          h.delete("card")
          h["type"] = "sepa_debit"
          h["sepa_debit"] = {"last4" => "3000"}
        end
      end

      it "saves the payment method with its own type" do
        result

        expect(payment.reload.payment_method.provider_method_type).to eq("sepa_debit")
      end
    end

    context "when the payment intent was not set up for off-session use" do
      let(:setup_future_usage) { "on_session" }

      it "creates no payment method" do
        expect { result }.not_to change(PaymentMethod, :count)

        expect(payment.reload.payment_method).to be_nil
        expect(payment.provider_payment_method_id).to eq(provider_payment_method_id)
      end
    end

    context "when the job was enqueued without setup_future_usage" do
      subject(:result) { described_class.call(payment:, provider_payment_method_id:) }

      it "creates no payment method" do
        expect { result }.not_to change(PaymentMethod, :count)

        expect(payment.reload.payment_method).to be_nil
        expect(payment.provider_payment_method_id).to eq(provider_payment_method_id)
      end
    end

    context "when the payment has no provider customer" do
      let(:payment) do
        create(
          :payment,
          payable: invoice,
          customer:,
          organization:,
          payment_provider: stripe_provider,
          payment_provider_customer: nil
        )
      end

      it "creates no payment method" do
        expect { result }.not_to change(PaymentMethod, :count)

        expect(result).to be_success
        expect(payment.reload.payment_method).to be_nil
        expect(payment.provider_payment_method_id).to eq(provider_payment_method_id)
      end
    end
  end

  context "when the payment already stores the method data (retry)" do
    let(:payment) do
      create(
        :payment,
        payable: invoice,
        customer:,
        organization:,
        payment_provider: stripe_provider,
        payment_provider_customer: stripe_customer,
        provider_payment_method_id:,
        provider_payment_method_data:
      )
    end
    let(:provider_payment_method_data) { {"type" => "sepa_debit", "last4" => "3000"} }

    it "creates the payment method from the stored data without calling Stripe" do
      expect { result }.to change(PaymentMethod, :count).by(1)

      expect(stripe_request).not_to have_been_requested
      payment_method = payment.reload.payment_method
      expect(payment_method.provider_method_type).to eq("sepa_debit")
      expect(payment_method.details).to eq({"type" => "sepa_debit", "last4" => "3000"})
    end

    context "with empty data and an existing payment method" do
      let(:provider_payment_method_data) { {} }
      let(:payment_method) do
        create(
          :payment_method,
          organization:,
          customer:,
          payment_provider_customer: stripe_customer,
          provider_method_id: provider_payment_method_id,
          details: {"last4" => "9876", "brand" => "Visa"}
        )
      end

      before { payment_method }

      it "attaches the payment method and keeps its details" do
        expect { result }.not_to change(PaymentMethod, :count)

        expect(stripe_request).not_to have_been_requested
        expect(payment.reload.payment_method).to eq(payment_method)
        expect(payment_method.reload.details).to eq({"last4" => "9876", "brand" => "Visa"})
      end
    end
  end

  context "when payment method creation raises BaseService::LockAcquisitionFailure" do
    before do
      allow(PaymentMethods::FindOrCreateFromProviderService)
        .to receive(:call!)
        .and_raise(BaseService::LockAcquisitionFailure.new(nil, code: "lock_acquisition_failed", error_message: "Failed to acquire lock"))
    end

    it "raises the failure" do
      expect { result }.to raise_error(BaseService::LockAcquisitionFailure)
    end
  end
end
