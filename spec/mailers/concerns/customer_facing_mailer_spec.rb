# frozen_string_literal: true

require "rails_helper"

RSpec.describe CustomerFacingMailer do
  # They write to an organization's members or to Lago users, never to its customers.
  let(:member_mailers) do
    %w[AdminMailer ApiKeyMailer DataExportMailer OrganizationMailer PasswordResetMailer SignupMailer]
  end

  before { Rails.autoloaders.main.eager_load_dir(Rails.root.join("app/mailers").to_s) }

  it "is included by every mailer not listed as writing to members" do
    unclassified = ApplicationMailer.descendants.select(&:name).reject { it.include?(described_class) }.map(&:name)

    expect(unclassified).to match_array(member_mailers)
  end

  describe "an organization whose billing is paused" do
    include_context "with self-serve enabled"

    let(:customer) { create(:customer, organization:, email: "customer@example.com") }
    let(:payment_request) { create(:payment_request, organization:, customer:, email: "customer@example.com") }
    let(:invoice) { create(:invoice, organization:, customer:, fees_amount_cents: 100) }

    before do
      allow(Invoices::GeneratePdfService).to receive(:call)
      allow(PaymentRequests::Payments::GeneratePaymentUrlService).to receive(:call).and_call_original
      invoice.file.attach(io: StringIO.new("pdf"), filename: "invoice.pdf")
      customer.billing_entity.update!(email: "billing@example.com")
    end

    shared_examples "no customer email" do
      it "sends no invoice email" do
        expect { InvoiceMailer.with(invoice:).created.deliver_now }.not_to change { ActionMailer::Base.deliveries.count }
      end

      it "sends no payment request email and creates no payment link" do
        expect { PaymentRequestMailer.with(payment_request:).requested.deliver_now }
          .not_to change { ActionMailer::Base.deliveries.count }
        expect(PaymentRequests::Payments::GeneratePaymentUrlService).not_to have_received(:call)
      end
    end

    context "when it is deactivated" do
      let(:organization) { create(:organization, :deactivated) }

      it_behaves_like "no customer email"
    end

    context "when it is a sandbox locked with its production" do
      let(:production) { create(:organization, :deactivated, deactivation_reason: "fraud") }
      let(:organization) { create(:organization, :sandbox, production_organization: production) }

      before { create(:membership, organization:, roles: [:admin]) }

      it_behaves_like "no customer email"
    end

    context "when it is active" do
      let(:organization) { create(:organization) }

      it "sends the emails" do
        expect { InvoiceMailer.with(invoice:).created.deliver_now }.to change { ActionMailer::Base.deliveries.count }.by(1)
        expect { PaymentRequestMailer.with(payment_request:).requested.deliver_now }
          .to change { ActionMailer::Base.deliveries.count }.by(1)
      end
    end
  end
end
