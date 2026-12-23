# frozen_string_literal: true

RSpec.describe PaymentIntents::ExpireService do
  describe ".call" do
    subject(:result) { described_class.call(invoice:) }

    before_all do
      create_default(:organization)
    end

    let(:payment_provider) { "stripe" }
    let(:customer) { create(:customer, payment_provider:) }
    let(:invoice) { create(:invoice, customer:) }

    context "when the customer is on Stripe" do
      let(:payment_provider_service) { Invoices::Payments::StripeService }

      before do
        allow(payment_provider_service)
          .to receive(:call!)
          .and_return(Invoices::Payments::StripeService::RESULTS.fetch(:expire_payment_url).new)

        allow(Rails.logger).to receive(:warn)
      end

      context "when an active payment intent has a provider session id" do
        let!(:payment_intent) { create(:payment_intent, invoice:, provider_session_id: "cs_123") }

        it "expires the provider checkout session and the payment intent" do
          expect { result }.to change { payment_intent.reload.status }.from("active").to("expired")
          expect(payment_provider_service).to have_received(:call!).with(:expire_payment_url, invoice, payment_intent)
        end

        it "retires the payment intent from the reuse window" do
          result

          expect(PaymentIntent.non_expired.where(invoice:)).to be_empty
        end

        it "does not log a skip" do
          result

          expect(Rails.logger).not_to have_received(:warn)
        end

        context "when Stripe cannot be reached" do
          before do
            allow(payment_provider_service).to receive(:call!).and_raise(::Stripe::APIConnectionError.new("boom"))
          end

          it "raises the error and keeps the payment intent active" do
            expect { result }.to raise_error(::Stripe::APIConnectionError)

            expect(payment_intent.reload).to be_active
          end
        end

        context "when the provider call fails for another reason" do
          before do
            allow(payment_provider_service).to receive(:call!).and_raise(ArgumentError, "bug")
          end

          it "raises the error and keeps the payment intent active" do
            expect { result }.to raise_error(ArgumentError, "bug")

            expect(payment_intent.reload).to be_active
          end
        end
      end

      context "when an active payment intent has no provider session id" do
        let!(:payment_intent) { create(:payment_intent, invoice:, provider_session_id: nil) }

        it "expires the payment intent without calling the provider" do
          expect { result }.to change { payment_intent.reload.status }.from("active").to("expired")
          expect(payment_provider_service).not_to have_received(:call!)
        end
      end

      context "when the link is saved after the payment intent was read" do
        let!(:payment_intent) { create(:payment_intent, invoice:, payment_url: nil, provider_session_id: nil) }
        let(:relation) { PaymentIntent.where(id: payment_intent.id) }

        before do
          allow(PaymentIntent).to receive(:where).and_call_original
          allow(PaymentIntent).to receive(:where).with(invoice:).and_return(relation)
          allow(relation).to receive(:active).and_return(relation)
          allow(relation).to receive(:find_each) do |&block|
            stale_intent = PaymentIntent.find(payment_intent.id)
            payment_intent.update!(payment_url: "https://example.com/late", provider_session_id: "cs_late")
            block.call(stale_intent)
          end
        end

        it "expires the payment intent and enqueues a job to close the link" do
          expect { result }.to have_enqueued_job(PaymentIntents::ExpireJob)
            .with(invoice, having_attributes(provider_session_id: "cs_late"))

          expect(payment_intent.reload).to be_expired
        end
      end

      context "when there is no active payment intent" do
        let!(:expired_intent) { create(:payment_intent, :expired, invoice:, provider_session_id: "cs_123") }

        it "does nothing" do
          result

          expect(expired_intent.reload.status).to eq("expired")
          expect(payment_provider_service).not_to have_received(:call!)
        end
      end
    end

    context "when a payment intent is given" do
      subject(:result) { described_class.call(invoice:, payment_intent:) }

      let(:customer) { create(:customer, :with_stripe_payment_provider) }
      let(:payment_intent) { create(:payment_intent, :expired, invoice:, provider_session_id: "cs_old") }
      let!(:newer_intent) { create(:payment_intent, invoice:, provider_session_id: "cs_new") }

      before do
        allow(::Stripe::Checkout::Session).to receive(:retrieve)
          .and_return(::Stripe::Checkout::Session.construct_from(status: "open"))
        allow(::Stripe::Checkout::Session).to receive(:expire)
      end

      it "closes the session of that intent, already expired in Lago, and leaves the newer link open" do
        expect { result }.not_to change { newer_intent.reload.attributes }

        expect(result.payment_intents).to contain_exactly(payment_intent)
        expect(payment_intent.reload).to be_expired
        expect(newer_intent).to be_active
        expect(::Stripe::Checkout::Session).to have_received(:expire).once
        expect(::Stripe::Checkout::Session).to have_received(:expire).with("cs_old", {}, anything)
      end

      it "does not write the intent again" do
        expect { result }.not_to change { payment_intent.reload.attributes }
      end

      context "when it belongs to another invoice" do
        let(:payment_intent) { create(:payment_intent, provider_session_id: "cs_other") }

        it "does not touch it" do
          expect { result }.not_to change { payment_intent.reload.attributes }

          expect(::Stripe::Checkout::Session).not_to have_received(:expire)
        end
      end
    end

    context "when the customer has no payment provider" do
      let(:payment_provider) { nil }

      before do
        allow(Invoices::Payments::PaymentProviders::Factory).to receive(:for).and_call_original
        allow(Invoices::Payments::PaymentProviders::Factory).to receive(:service_class).and_call_original
        allow(Rails.logger).to receive(:warn)
      end

      context "when an active payment intent has a provider session id" do
        let!(:payment_intent) { create(:payment_intent, invoice:, provider_session_id: "cs_123") }

        it "expires the payment intent in Lago only and logs the skip" do
          freeze_time do
            expect(result).to be_success

            expect(payment_intent.reload).to be_expired
            expect(payment_intent.expires_at).to be <= Time.current
          end

          expect(Invoices::Payments::PaymentProviders::Factory).not_to have_received(:for)
          expect(Invoices::Payments::PaymentProviders::Factory).not_to have_received(:service_class)
          expect(Rails.logger).to have_received(:warn).with(a_string_including(invoice.id, payment_intent.id))
        end
      end

      context "when an active payment intent has no provider session id" do
        let!(:payment_intent) { create(:payment_intent, invoice:, provider_session_id: nil) }

        it "expires the payment intent without logging a skip" do
          expect { result }.to change { payment_intent.reload.status }.from("active").to("expired")

          expect(Rails.logger).not_to have_received(:warn)
        end
      end
    end

    context "when the customer's provider cannot expire payment links" do
      let(:payment_provider) { "gocardless" }

      let!(:payment_intent) { create(:payment_intent, invoice:, provider_session_id: "cs_123") }

      before do
        allow(Invoices::Payments::PaymentProviders::Factory).to receive(:for).and_call_original
        allow(Invoices::Payments::GocardlessService).to receive(:call!).and_call_original
        allow(Rails.logger).to receive(:warn)
      end

      it "expires the payment intent in Lago only and logs the skip" do
        freeze_time do
          expect(result).to be_success

          expect(payment_intent.reload).to be_expired
          expect(payment_intent.expires_at).to be <= Time.current
        end

        expect(Invoices::Payments::PaymentProviders::Factory).not_to have_received(:for)
        expect(Invoices::Payments::GocardlessService).not_to have_received(:call!)
        expect(Rails.logger).to have_received(:warn).with(a_string_including(invoice.id, payment_intent.id))
      end
    end
  end
end
