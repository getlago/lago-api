# frozen_string_literal: true

RSpec.describe PaymentIntents::FetchService do
  describe ".call" do
    subject(:result) { described_class.call(invoice:, success_redirect_url:) }

    let(:success_redirect_url) { nil }

    before_all do
      create_default(:organization)
      create_default(:customer)
    end

    context "when invoice does not exist" do
      let(:invoice) { nil }

      it "fails with invoice not found error" do
        expect(result).to be_failure
        expect(result.error.error_code).to eq("invoice_not_found")
      end
    end

    context "when invoice exists" do
      let(:invoice) { create(:invoice) }
      let(:payment_provider_service) { class_double(Invoices::Payments::StripeService) }
      let(:payment_url) { "https://example.com/payment" }
      let(:generate_payment_url_result) { Invoices::Payments::StripeService::RESULTS.fetch(:generate_payment_url).new }

      before do
        allow(Invoices::Payments::PaymentProviders::Factory)
          .to receive(:for)
          .with(invoice)
          .and_return(payment_provider_service)

        allow(payment_provider_service)
          .to receive(:call!)
          .with(:generate_payment_url, invoice, instance_of(PaymentIntent))
          .and_return(generate_payment_url_result.tap { |r| r.payment_url = payment_url })
      end

      context "when active payment intent exists" do
        let!(:payment_intent) { create(:payment_intent, invoice:, payment_url:) }

        it "returns the existing payment intent" do
          expect(result).to be_success
          expect(result.payment_intent).to eq(payment_intent)
          expect(payment_provider_service).not_to have_received(:call!)
        end
      end

      context "when the active payment intent has a success URL" do
        let(:url) { "https://app.eu.getlago.com" }
        let(:session) { ::Stripe::Checkout::Session.construct_from(status: "open") }
        let!(:payment_intent) do
          create(:payment_intent, invoice:, payment_url: "https://example.com/previous", provider_session_id: "cs_123", success_redirect_url: url)
        end

        before do
          stripe_provider = create(:stripe_provider, organization: invoice.organization)
          invoice.customer.update!(payment_provider: "stripe", payment_provider_code: stripe_provider.code)
          allow(::Stripe::Checkout::Session).to receive(:retrieve).and_return(session)
          allow(::Stripe::Checkout::Session).to receive(:expire)
        end

        context "with the same URL" do
          let(:success_redirect_url) { url }

          it "returns the existing payment intent" do
            expect(result.payment_intent).to eq(payment_intent)
            expect(payment_provider_service).not_to have_received(:call!)
            expect(::Stripe::Checkout::Session).not_to have_received(:expire)
          end
        end

        ["https://app.getlago.com", nil].each do |other_url|
          context "with #{other_url || "no URL"}" do
            let(:success_redirect_url) { other_url }

            it "expires it with its Stripe session and returns a new one" do
              expect(result).to be_success
              expect(result.payment_intent).not_to eq(payment_intent)
              expect(result.payment_intent).to have_attributes(payment_url:, success_redirect_url: other_url)
              expect(payment_intent.reload).to be_expired
              expect(::Stripe::Checkout::Session).to have_received(:expire).with("cs_123", {}, anything)
            end
          end
        end

        context "when the payer completed the session" do
          let(:success_redirect_url) { "https://app.getlago.com" }
          let(:session) { ::Stripe::Checkout::Session.construct_from(status: "complete") }

          it "returns the existing payment intent without creating another session" do
            expect(result.payment_intent).to eq(payment_intent)
            expect(payment_intent.reload).to be_active
            expect(::Stripe::Checkout::Session).not_to have_received(:expire)
            expect(payment_provider_service).not_to have_received(:call!)
          end
        end

        context "when the customer's Stripe account does not hold the session" do
          let(:success_redirect_url) { "https://app.getlago.com" }

          before do
            allow(::Stripe::Checkout::Session).to receive(:retrieve)
              .and_raise(::Stripe::InvalidRequestError.new("No such checkout session", "id", code: "resource_missing"))
          end

          it "returns the existing payment intent without creating another session" do
            expect(result.payment_intent).to eq(payment_intent)
            expect(payment_intent.reload).to be_active
            expect(payment_provider_service).not_to have_received(:call!)
          end
        end

        context "when the customer is no longer on Stripe" do
          before { invoice.customer.update!(payment_provider: "adyen") }

          it "returns the existing payment intent without calling Stripe" do
            expect(result.payment_intent).to eq(payment_intent)
            expect(::Stripe::Checkout::Session).not_to have_received(:retrieve)
            expect(payment_provider_service).not_to have_received(:call!)
          end
        end

        context "when Stripe cannot be reached" do
          before { allow(::Stripe::Checkout::Session).to receive(:retrieve).and_raise(::Stripe::APIConnectionError.new("Connection refused")) }

          it "returns a third-party failure and keeps the intent active" do
            expect(result.error).to be_a(BaseService::ThirdPartyFailure)
            expect(payment_intent.reload).to be_active
            expect(payment_provider_service).not_to have_received(:call!)
          end
        end

        context "when Stripe limits the request rate" do
          before { allow(::Stripe::Checkout::Session).to receive(:retrieve).and_raise(::Stripe::RateLimitError.new("Too many requests")) }

          it "raises the Stripe error and keeps the intent active" do
            expect { result }.to raise_error(::Stripe::RateLimitError)
            expect(payment_intent.reload).to be_active
          end
        end

        context "when Stripe refuses the API key" do
          before { allow(::Stripe::Checkout::Session).to receive(:retrieve).and_raise(::Stripe::AuthenticationError.new("Invalid API Key")) }

          it "returns a third-party failure and keeps the intent active" do
            expect(result.error).to be_a(BaseService::ThirdPartyFailure)
            expect(result.error).to have_attributes(third_party: "Stripe", error_message: "Invalid API Key")
            expect(payment_intent.reload).to be_active
            expect(payment_provider_service).not_to have_received(:call!)
          end
        end
      end

      context "when the active payment intent has no success URL" do
        let(:success_redirect_url) { "https://app.eu.getlago.com" }
        let(:session) { ::Stripe::Checkout::Session.construct_from(status: "open") }
        let!(:payment_intent) { create(:payment_intent, invoice:, payment_url: "https://example.com/previous", provider_session_id: "cs_123") }

        before do
          stripe_provider = create(:stripe_provider, organization: invoice.organization)
          invoice.customer.update!(payment_provider: "stripe", payment_provider_code: stripe_provider.code)
          allow(::Stripe::Checkout::Session).to receive(:retrieve).and_return(session)
          allow(::Stripe::Checkout::Session).to receive(:expire)
        end

        it "expires it with its Stripe session and returns a new one" do
          expect(result).to be_success
          expect(result.payment_intent).not_to eq(payment_intent)
          expect(result.payment_intent).to have_attributes(payment_url:, success_redirect_url:)
          expect(payment_intent.reload).to be_expired
          expect(::Stripe::Checkout::Session).to have_received(:expire).with("cs_123", {}, anything)
        end

        context "when its link has no Stripe session" do
          before { payment_intent.update!(provider_session_id: nil) }

          it "returns the existing payment intent, which Lago cannot close" do
            expect(result.payment_intent).to eq(payment_intent)
            expect(::Stripe::Checkout::Session).not_to have_received(:retrieve)
            expect(payment_provider_service).not_to have_received(:call!)
          end
        end
      end

      context "when payment intent exists but has no payment URL" do
        let!(:payment_intent) { create(:payment_intent, invoice:, payment_url: nil) }

        it "returns intent with generated payment URL" do
          expect(result).to be_success
          expect(result.payment_intent).to eq(payment_intent)
          expect(result.payment_intent.payment_url).to eq(payment_url)
          expect(payment_provider_service).to have_received(:call!).with(:generate_payment_url, invoice, instance_of(PaymentIntent))
        end

        it "persists the provider session id returned by the provider" do
          allow(payment_provider_service)
            .to receive(:call!)
            .with(:generate_payment_url, invoice, instance_of(PaymentIntent))
            .and_return(generate_payment_url_result.tap do |r|
              r.payment_url = payment_url
              r.provider_session_id = "cs_123"
            end)

          expect(result.payment_intent.provider_session_id).to eq("cs_123")
        end

        context "with a provider that returns no checkout session" do
          let(:payment_provider_service) { class_double(Invoices::Payments::AdyenService) }
          let(:generate_payment_url_result) { Invoices::Payments::AdyenService::RESULTS.fetch(:generate_payment_url).new }

          it "saves the payment URL without a session id" do
            expect(result).to be_success
            expect(result.payment_intent).to have_attributes(payment_url:, provider_session_id: nil)
          end
        end
      end

      context "when payment provider fails to generate URL" do
        before do
          allow(payment_provider_service)
            .to receive(:call!)
            .with(:generate_payment_url, invoice, instance_of(PaymentIntent))
            .and_return(generate_payment_url_result.tap { |r| r.payment_url = nil })
        end

        it "fails with payment provider error" do
          expect(result).to be_failure
          expect(result.error.messages).to eq({base: ["payment_provider_error"]})
        end
      end

      context "when awaiting expiration payment intent exists" do
        let!(:awaiting_expiration_intent) { create(:payment_intent, :awaiting_expiration, invoice:) }

        it "expires awaiting expiration payment intent" do
          expect { result }.to change { awaiting_expiration_intent.reload.status }.to("expired")
        end

        it "returns new payment intent" do
          expect(result).to be_success
          expect(result.payment_intent.payment_url).to eq(payment_url)
          expect(payment_provider_service).to have_received(:call!).with(:generate_payment_url, invoice, instance_of(PaymentIntent))
        end
      end

      context "when the invoice changes while its link is being created" do
        let(:invoice) { create(:invoice, total_amount_cents: 1000, total_paid_amount_cents: 0) }
        let(:same_invoice) { Invoice.find(invoice.id) }
        let(:expire_jobs) { 1 }
        let(:late_intent) { PaymentIntent.find_by(provider_session_id: "cs_late") }

        def link(session_id)
          generate_payment_url_result.class.new.tap do |r|
            r.payment_url = "https://example.com/#{session_id}"
            r.provider_session_id = session_id
          end
        end

        shared_examples "a link refused as outdated" do
          it "expires the link, enqueues a job to close it, and asks for a retry" do
            result = nil
            expect { result = described_class.call(invoice:) }.to have_enqueued_job(PaymentIntents::ExpireJob)
              .with(invoice, having_attributes(provider_session_id: "cs_late")).exactly(expire_jobs).times

            expect(result.error).to be_a(BaseService::LockAcquisitionFailure)
            expect(late_intent).to be_expired
            expect(PaymentIntent.non_expired.where(id: late_intent.id)).to be_empty
          end
        end

        context "with a change saved after the request loaded the invoice" do
          before do
            invoice
            allow(payment_provider_service).to receive(:call!).and_return(link("cs_late"))
          end

          context "when it is a partial payment" do
            before { Invoices::UpdateService.call!(invoice: same_invoice, params: {total_paid_amount_cents: 400}) }

            it_behaves_like "a link refused as outdated"

            it "creates a new link on the next request" do
              described_class.call(invoice:)
              allow(payment_provider_service).to receive(:call!).and_return(link("cs_new"))

              expect(described_class.call(invoice: same_invoice.reload).payment_intent)
                .to have_attributes(status: "active", payment_url: "https://example.com/cs_new")
            end
          end

          context "when it marks the invoice as paid without a paid amount" do
            before { Invoices::UpdateService.call!(invoice: same_invoice, params: {payment_status: "succeeded"}) }

            it_behaves_like "a link refused as outdated"
          end

          context "when it voids the invoice" do
            before { Invoices::VoidService.call!(invoice: same_invoice) }

            it_behaves_like "a link refused as outdated"
          end
        end

        context "with a partial payment saved while the provider answers" do
          # The change enqueues one before the session id is known, the late link enqueues the other.
          let(:expire_jobs) { 2 }

          before do
            allow(payment_provider_service).to receive(:call!) do
              Invoices::UpdateService.call!(invoice: same_invoice, params: {total_paid_amount_cents: 400})
              link("cs_late")
            end
          end

          it_behaves_like "a link refused as outdated"
        end

        context "with the Stripe consent setting changed while the provider answers" do
          let(:stripe_provider) { create(:stripe_provider, organization: invoice.organization) }

          before do
            create(:stripe_customer, customer: invoice.customer, payment_provider: stripe_provider)
            allow(payment_provider_service).to receive(:call!) do
              PaymentProviders::Stripe::ExpirePaymentIntentsService.call!(stripe_provider)
              link("cs_late")
            end
          end

          it_behaves_like "a link refused as outdated"
        end

        context "with an offset settlement saved while the provider answers" do
          # The change enqueues one before the session id is known, the late link enqueues the other.
          let(:expire_jobs) { 2 }

          before do
            allow(payment_provider_service).to receive(:call!) do
              credit_note = create(:credit_note, invoice: same_invoice, customer: invoice.customer, status: :finalized,
                total_amount_cents: 400, offset_amount_cents: 400)
              InvoiceSettlements::CreateService.call!(
                invoice: same_invoice, amount_cents: 400, amount_currency: "EUR", source_credit_note: credit_note
              )
              link("cs_late")
            end
          end

          it_behaves_like "a link refused as outdated"
        end

        context "with a newer link created while the provider answers" do
          let(:expire_jobs) { 2 }
          let(:newer_intent) { create(:payment_intent, invoice:, provider_session_id: "cs_new") }

          before do
            allow(payment_provider_service).to receive(:call!) do
              PaymentIntents::InvalidateService.call!(invoice: same_invoice)
              newer_intent
              link("cs_late")
            end
          end

          it_behaves_like "a link refused as outdated"

          it "keeps the newer link" do
            described_class.call(invoice:)

            expect(newer_intent.reload).to have_attributes(status: "active", provider_session_id: "cs_new")
          end
        end
      end

      it "holds the lock of the invoice" do
        allow(PaymentIntents::LockService).to receive(:call).and_call_original

        expect(result).to be_success
        expect(PaymentIntents::LockService).to have_received(:call).with(invoice:)
      end

      context "when another request holds the lock of the invoice" do
        before { allow(PaymentIntents::LockService).to receive(:call).and_raise(BaseLockService::FailedToAcquireLock, "Failed to acquire lock") }

        it "returns a lock failure, which a retry overcomes" do
          expect(result.error).to be_a(BaseService::LockAcquisitionFailure)
          expect(payment_provider_service).not_to have_received(:call!)
        end
      end

      context "when a concurrent request creates the active intent first" do
        let(:database_error) { PG::UniqueViolation.new("duplicate value") }
        let(:constraint) { "index_payment_intents_on_invoice_id_and_status" }

        before do
          allow(database_error).to receive(:result).and_return(instance_double(PG::Result, error_field: constraint))
          allow(PaymentIntent).to receive(:create!) { raise ActiveRecord::RecordNotUnique, "duplicate value", cause: database_error }
        end

        it "returns a lock failure, which a retry overcomes" do
          expect(result.error).to be_a(BaseService::LockAcquisitionFailure)
          expect(payment_provider_service).not_to have_received(:call!)
        end

        context "with another unique violation" do
          let(:constraint) { "payment_intents_pkey" }

          it "does not hide the database error" do
            expect { result }.to raise_error(ActiveRecord::RecordNotUnique)
          end
        end
      end
    end
  end
end
