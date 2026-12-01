# frozen_string_literal: true

require "rails_helper"

RSpec.describe Webhooks::Invoices::VoidedService do
  subject(:webhook_service) { described_class.new(object: invoice) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:subscription) { create(:subscription, organization:) }
  let(:invoice) { create(:invoice, customer:, organization:) }

  before do
    create_list(:fee, 2, invoice:)
    create_list(:credit, 2, invoice:)
  end

  describe ".call" do
    it_behaves_like "creates webhook", "invoice.voided", "invoice", {"fees" => Array, "credits" => Array}
    it_behaves_like "sends the catalog invoice on v2"
    it_behaves_like "omits fees of large invoices", %i[customer billing_periods subscriptions credits applied_taxes]
  end
end
