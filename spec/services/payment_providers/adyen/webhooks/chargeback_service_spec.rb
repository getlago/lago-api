# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Adyen::Webhooks::ChargebackService do
  subject(:service) { described_class.new(organization_id:, event_json:) }

  let(:organization_id) { organization.id }
  let(:membership) { create(:membership, organization:) }
  let(:payment) { create(:payment, payable: invoice, provider_payment_id: "9913333333333333") }
  let(:invoice) { create(:invoice, customer:, organization:, status:, payment_status: "succeeded") }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:customer) { create_default(:customer, organization:) }

  describe "#call" do
    before { payment }

    context "when dispute is lost" do
      let(:event_json) do
        path = Rails.root.join("spec/fixtures/adyen/chargeback_lost_event.json")
        JSON.parse(File.read(path))["notificationItems"].first["NotificationRequestItem"].to_json
      end

      context "when payment belongs to another organization" do
        let(:status) { "finalized" }
        let(:organization_id) { create(:organization).id }

        it "does not mark the invoice payment dispute as lost" do
          result = service.call

          expect(result).to be_success
          expect(invoice.reload.payment_dispute_lost_at).to be_nil
        end
      end

      context "when only the dispute reference matches a payment" do
        let(:status) { "finalized" }
        let(:payment) { create(:payment, payable: invoice, provider_payment_id: "9915555555555555") }

        it "does not mark the invoice payment dispute as lost" do
          result = service.call

          expect(result).to be_success
          expect(invoice.reload.payment_dispute_lost_at).to be_nil
        end
      end

      context "when the event has no originalReference" do
        let(:status) { "finalized" }
        let(:payment) { create(:payment, payable: invoice, provider_payment_id: nil) }
        let(:event_json) do
          path = Rails.root.join("spec/fixtures/adyen/chargeback_lost_event.json")
          item = JSON.parse(File.read(path))["notificationItems"].first["NotificationRequestItem"]
          item.except("originalReference").to_json
        end

        it "does not mark a payment without a provider id as dispute lost" do
          result = service.call

          expect(result).to be_success
          expect(invoice.reload.payment_dispute_lost_at).to be_nil
          expect(SendWebhookJob).not_to have_been_enqueued
        end
      end

      context "when invoice is draft" do
        let(:status) { "draft" }

        it "does not updates invoice payment dispute lost" do
          expect do
            service.call
            payment.payable.reload
          end.not_to change(payment.payable.reload, :payment_dispute_lost_at).from(nil)
        end

        it "does not deliver webhook" do
          expect { service.call }.not_to have_enqueued_job(SendWebhookJob)
        end
      end

      context "when invoice is finalized" do
        let(:status) { "finalized" }

        it "updates invoice payment dispute lost" do
          expect do
            service.call
            payment.payable.reload
          end.to change(payment.payable, :payment_dispute_lost_at).from(nil)
        end

        it "delivers a webhook" do
          expect do
            service.call
            payment.payable.reload
          end.to have_enqueued_job(SendWebhookJob).with(
            "invoice.payment_dispute_lost",
            payment.payable,
            provider_error: "Merchandise/Services Not Received"
          )
        end
      end
    end

    context "when dispute is won" do
      let(:event_json) do
        path = Rails.root.join("spec/fixtures/adyen/chargeback_won_event.json")
        JSON.parse(File.read(path))["notificationItems"].first["NotificationRequestItem"].to_json
      end

      context "when invoice is draft" do
        let(:status) { "draft" }

        it "does not updates invoice payment dispute lost" do
          expect do
            service.call
            payment.payable.reload
          end.not_to change(payment.payable.reload, :payment_dispute_lost_at).from(nil)
        end

        it "does not deliver webhook" do
          expect { service.call }.not_to have_enqueued_job(SendWebhookJob)
        end
      end

      context "when invoice is finalized" do
        let(:status) { "finalized" }

        it "does not updates invoice payment dispute lost" do
          expect do
            service.call
            payment.payable.reload
          end.not_to change(payment.payable.reload, :payment_dispute_lost_at).from(nil)
        end

        it "does not deliver webhook" do
          expect { service.call }.not_to have_enqueued_job(SendWebhookJob)
        end
      end
    end
  end
end
