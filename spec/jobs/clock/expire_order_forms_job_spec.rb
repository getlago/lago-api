# frozen_string_literal: true

require "rails_helper"

RSpec.describe Clock::ExpireOrderFormsJob, job: true do
  let(:organization) { create(:organization, feature_flags: ["order_forms"]) }
  let(:customer) { create(:customer, organization:) }

  let!(:expired_order_form) { create(:order_form, :expired_yesterday, customer:, organization:) }
  let!(:future_order_form) { create(:order_form, :expiring_tomorrow, customer:, organization:) }
  let!(:no_expiry_order_form) { create(:order_form, customer:, organization:, expires_at: nil) }
  let!(:already_expired_order_form) { create(:order_form, :expired, customer:, organization:) }
  let!(:voided_order_form) { create(:order_form, :voided, customer:, organization:) }

  describe ".perform" do
    it "enqueues ExpireOrderFormJob only for generated order forms past expires_at", :premium do
      described_class.perform_now

      expect(OrderForms::ExpireOrderFormJob).to have_been_enqueued.with(expired_order_form)
      expect(OrderForms::ExpireOrderFormJob).not_to have_been_enqueued.with(future_order_form)
      expect(OrderForms::ExpireOrderFormJob).not_to have_been_enqueued.with(no_expiry_order_form)
      expect(OrderForms::ExpireOrderFormJob).not_to have_been_enqueued.with(already_expired_order_form)
      expect(OrderForms::ExpireOrderFormJob).not_to have_been_enqueued.with(voided_order_form)
    end

    context "when the organization does not have the order_forms feature flag", :premium do
      let(:organization) { create(:organization, feature_flags: []) }

      it "does not enqueue ExpireOrderFormJob and leaves the order form generated" do
        described_class.perform_now

        expect(OrderForms::ExpireOrderFormJob).not_to have_been_enqueued
        expect(expired_order_form.reload).to be_generated
      end
    end

    context "without a premium license" do
      it "does not enqueue ExpireOrderFormJob and leaves the order form generated" do
        described_class.perform_now

        expect(OrderForms::ExpireOrderFormJob).not_to have_been_enqueued
        expect(expired_order_form.reload).to be_generated
      end
    end

    context "with an enabled and a disabled organization", :premium do
      let(:disabled_organization) { create(:organization, feature_flags: []) }
      let(:disabled_customer) { create(:customer, organization: disabled_organization) }
      let(:disabled_order_form) do
        create(:order_form, :expired_yesterday, customer: disabled_customer, organization: disabled_organization)
      end

      before { disabled_order_form }

      it "enqueues ExpireOrderFormJob only for the enabled organization" do
        described_class.perform_now

        expect(OrderForms::ExpireOrderFormJob).to have_been_enqueued.with(expired_order_form)
        expect(OrderForms::ExpireOrderFormJob).not_to have_been_enqueued.with(disabled_order_form)
      end
    end
  end
end
