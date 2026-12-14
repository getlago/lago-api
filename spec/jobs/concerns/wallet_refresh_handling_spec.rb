# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletRefreshHandling do
  [Customers::RefreshWalletJob, WalletStamps::ReadjustJob].each do |job_class|
    describe job_class do
      let(:handled) { job_class.rescue_handlers.map(&:first) }
      let(:customer) { create(:customer) }

      it "includes the shared retries and tax handling" do
        expect(job_class.ancestors).to include(described_class)
      end

      it "retries the wallets changed under it, the throttling of the provider and the retryable errors of the tax aggregator" do
        expect(handled).to include("ActiveRecord::StaleObjectError", "BaseService::TooManyProviderRequestsFailure")
        expect(handled).to include(*Integrations::Aggregator::BaseService.retryable_errors.map(&:name))
      end

      it "records a tax error for an invalid customer address and swallows the failure" do
        failure = BaseService::ValidationFailure.new(
          BaseService::Result.new,
          messages: {tax_error: [Integrations::Aggregator::Taxes::BaseService::CUSTOMER_ADDRESS_INVALID]}
        )
        job = job_class.new(customer)

        expect { job.send(:record_tax_error, customer, failure) }.to change { customer.error_details.tax_error.count }.by(1)
      end

      it "raises any other validation failure" do
        failure = BaseService::ValidationFailure.new(BaseService::Result.new, messages: {base: ["nope"]})

        expect { job_class.new(customer).send(:record_tax_error, customer, failure) }.to raise_error(failure)
      end
    end
  end
end
