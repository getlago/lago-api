# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentIntents::InvalidateService do
  subject(:result) { described_class.call(invoice:) }

  before_all do
    create_default(:organization)
    create_default(:customer)
  end

  let(:invoice) { create(:invoice) }

  context "when the invoice has an active payment intent" do
    let!(:payment_intent) { create(:payment_intent, invoice:, provider_session_id: "cs_123") }

    it "expires the payment intent now" do
      freeze_time do
        expect(result).to be_success
        expect(result.payment_intent).to eq(payment_intent)
        expect(payment_intent.reload.status).to eq("expired")
        expect(payment_intent.expires_at).to eq(Time.current)
        expect(PaymentIntent.non_expired.where(invoice:)).to be_empty
      end
    end

    it "enqueues the expire job for that payment intent after commit" do
      expect { result }
        .to have_enqueued_job_after_commit(PaymentIntents::ExpireJob)
        .with(invoice, payment_intent)
    end

    context "when the surrounding transaction rolls back" do
      it "keeps the payment intent active and enqueues no job" do
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            described_class.call(invoice:)
            raise ActiveRecord::Rollback
          end
        end.not_to have_enqueued_job(PaymentIntents::ExpireJob)

        expect(payment_intent.reload.status).to eq("active")
      end
    end
  end

  context "when the invoice has no active payment intent" do
    let!(:expired_intent) { create(:payment_intent, :expired, invoice:) }

    it "leaves the expired intent untouched and enqueues no job" do
      expect { result }
        .to not_change { expired_intent.reload.attributes }
        .and not_have_enqueued_job(PaymentIntents::ExpireJob)

      expect(result).to be_success
      expect(result.payment_intent).to be_nil
    end
  end

  context "when another invoice has an active payment intent" do
    let!(:other_intent) { create(:payment_intent) }

    it "does not touch it" do
      expect { result }
        .to not_change { other_intent.reload.status }
        .and not_have_enqueued_job(PaymentIntents::ExpireJob)

      expect(result.payment_intent).to be_nil
    end
  end
end
