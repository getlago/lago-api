# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentRequests::Payments::CreateJob do
  let(:payment_request) { create(:payment_request) }

  let(:service_result) { PaymentRequests::Payments::CreateService::Result.new }
  let(:payment_provider) { "stripe" }

  before do
    allow(PaymentRequests::Payments::CreateService).to receive(:call!)
      .with(payable: payment_request, payment_provider:, payment_method_params: {})
      .and_return(service_result)
  end

  it "calls the stripe create service" do
    described_class.perform_now(payable: payment_request, payment_provider:, payment_method_params: {})

    expect(PaymentRequests::Payments::CreateService).to have_received(:call!)
  end

  describe "retry_on" do
    [
      Invoices::Payments::ConnectionError.new(StandardError.new("Connection failed")),
      Invoices::Payments::RateLimitError.new(StandardError.new("Too many requests"))
    ].each do |error|
      context "when the provider raises #{error.class.name}" do
        before { allow(PaymentRequests::Payments::CreateService).to receive(:call!).and_raise(error) }

        it "retries the job" do
          assert_performed_jobs(6, only: [described_class]) do
            expect { described_class.perform_later(payable: payment_request, payment_provider:, payment_method_params: {}) }
              .to raise_error(error.class)
          end
        end
      end
    end
  end
end
