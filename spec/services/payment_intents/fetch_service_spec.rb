# frozen_string_literal: true

RSpec.describe PaymentIntents::FetchService do
  describe ".call" do
    subject(:result) { described_class.call(invoice:) }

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

          context "when it closes the invoice" do
            before { same_invoice.closed! }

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

        context "with another transaction holding the invoice for too long" do
          before do
            allow(payment_provider_service).to receive(:call!).and_return(link("cs_late"))
            allow(invoice).to receive(:lock!).and_raise(ActiveRecord::LockWaitTimeout)
          end

          it_behaves_like "a link refused as outdated"
        end

        context "with another transaction holding the invoice and its payment intent for too long" do
          before do
            allow(payment_provider_service).to receive(:call!) do |_, _, payment_intent|
              allow(payment_intent).to receive(:lock!).and_raise(ActiveRecord::LockWaitTimeout)
              link("cs_late")
            end
            allow(invoice).to receive(:lock!).and_raise(ActiveRecord::LockWaitTimeout)
          end

          it "asks for a retry without saving the link" do
            expect(result.error).to be_a(BaseService::LockAcquisitionFailure)
            expect(PaymentIntent.where(invoice:).pluck(:status, :payment_url)).to eq([["active", nil]])
            expect(PaymentIntents::ExpireJob).not_to have_been_enqueued
          end
        end
      end

      it "locks the invoice before its payment intent, with a short wait" do
        statements = []
        record = ->(*, payload) { statements << payload[:sql] if payload[:sql].match?(/lock_timeout|FOR UPDATE/) }

        ActiveSupport::Notifications.subscribed(record, "sql.active_record") { described_class.call(invoice:) }

        expect(statements).to match([
          "SET LOCAL lock_timeout = '3s'",
          a_string_matching(/FROM "invoices" .* FOR UPDATE/),
          a_string_matching(/FROM "payment_intents" .* FOR UPDATE/)
        ])
      end

      it "limits the wait to expire an outdated link" do
        create(:payment_intent, :awaiting_expiration, invoice:)
        statements = []
        record = ->(*, payload) { statements << payload[:sql] if payload[:sql].match?(/lock_timeout|UPDATE "payment_intents"/) }

        ActiveSupport::Notifications.subscribed(record, "sql.active_record") { described_class.call(invoice:) }

        expect(statements.first(2)).to match(["SET LOCAL lock_timeout = '3s'", a_string_starting_with('UPDATE "payment_intents"')])
      end

      context "when a concurrent request saves its link first" do
        let(:invoice) { create(:invoice, total_amount_cents: 1000, total_paid_amount_cents: 0) }
        let(:first_session_id) { "cs_first" }
        let(:second_session_id) { "cs_second" }
        let(:generate_payment_url_result) { Invoices::Payments::WhopService::RESULTS.fetch(:generate_payment_url).new }
        let(:change_after_first_link) { nil }
        let(:unused_intent) { PaymentIntent.find_by(provider_session_id: "cs_second") }

        before do
          allow(payment_provider_service).to receive(:call!) do |_, _, payment_intent|
            PaymentIntent.find(payment_intent.id).update!(payment_url: "https://example.com/first", provider_session_id: first_session_id)
            change_after_first_link&.call
            generate_payment_url_result.tap do |r|
              r.payment_url = "https://example.com/second"
              r.provider_session_id = second_session_id
            end
          end
        end

        it "returns the first link and closes the second" do
          expect { result }.to have_enqueued_job(PaymentIntents::ExpireJob)
            .with(invoice, having_attributes(provider_session_id: "cs_second")).once

          expect(result.payment_intent)
            .to have_attributes(status: "active", payment_url: "https://example.com/first", provider_session_id: "cs_first")
          expect(unused_intent).to be_expired
        end

        context "when this request read the amount due before the first one did" do
          before do
            invoice
            Invoice.find(invoice.id).update!(total_paid_amount_cents: 400)
          end

          it "returns the first link, which has the right amount" do
            expect(result.payment_intent).to have_attributes(status: "active", provider_session_id: "cs_first")
            expect(unused_intent).to be_expired
          end
        end

        context "when the amount due changes after the first link is saved" do
          let(:change_after_first_link) do
            -> { Invoices::UpdateService.call!(invoice: Invoice.find(invoice.id), params: {total_paid_amount_cents: 400}) }
          end

          it "closes both links and asks for a retry" do
            expect(result.error).to be_a(BaseService::LockAcquisitionFailure)
            expect(PaymentIntent.where(invoice:).pluck(:status, :provider_session_id))
              .to contain_exactly(["expired", "cs_first"], ["expired", "cs_second"])
            %w[cs_first cs_second].each do |provider_session_id|
              expect(PaymentIntents::ExpireJob).to have_been_enqueued
                .with(invoice, having_attributes(provider_session_id:)).at_least(:once)
            end
          end
        end

        context "when the provider returns the same session to both" do
          let(:second_session_id) { "cs_first" }

          it "returns that link and keeps it open" do
            expect(result.payment_intent).to have_attributes(status: "active", provider_session_id: "cs_first")
            expect(PaymentIntent.where(invoice:).count).to eq(1)
            expect(PaymentIntents::ExpireJob).not_to have_been_enqueued
          end
        end

        context "when another transaction holds the invoice for too long" do
          before { allow(invoice).to receive(:lock!).and_raise(ActiveRecord::LockWaitTimeout) }

          it "asks for a retry, keeps the first link and closes the second" do
            expect(result.error).to be_a(BaseService::LockAcquisitionFailure)
            expect(PaymentIntent.where(invoice:).pluck(:status, :provider_session_id))
              .to contain_exactly(["active", "cs_first"], ["expired", "cs_second"])
            expect(PaymentIntents::ExpireJob).to have_been_enqueued.once
              .with(invoice, having_attributes(provider_session_id: "cs_second"))
          end
        end

        context "with a provider that returns no checkout session" do
          let(:first_session_id) { nil }
          let(:second_session_id) { nil }

          it "returns the first link" do
            expect(result.payment_intent.payment_url).to eq("https://example.com/first")
            expect(PaymentIntent.where(invoice:).count).to eq(1)
            expect(PaymentIntents::ExpireJob).not_to have_been_enqueued
          end
        end
      end

      context "when a concurrent request creates the active intent first" do
        let(:non_expired) { instance_double(ActiveRecord::Relation) }
        let(:database_error) { PG::UniqueViolation.new("duplicate value") }
        let(:constraint) { "index_payment_intents_on_invoice_id_and_status" }

        before do
          allow(database_error).to receive(:result).and_return(instance_double(PG::Result, error_field: constraint))
          allow(PaymentIntent).to receive(:non_expired).and_return(non_expired)
          allow(non_expired).to receive(:find_or_create_by!) { raise ActiveRecord::RecordNotUnique, "duplicate value", cause: database_error }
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
