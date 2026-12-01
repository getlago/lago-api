# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::Invoices::PaymentStatusUpdatedService do
  subject(:webhook_service) { described_class.new(object: invoice) }

  let(:customer) { create(:customer, organization:) }
  let(:organization) { create(:organization) }
  let(:subscription) { create(:subscription, organization:, customer:) }
  let(:invoice) { create(:invoice, customer:, organization:) }

  describe ".call" do
    it_behaves_like "creates webhook", "invoice.payment_status_updated", "invoice"
    it_behaves_like "sends the catalog invoice on v2"
    it_behaves_like "omits fees of large invoices", %i[customer]
  end
end
