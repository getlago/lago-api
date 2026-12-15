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

      context "when the tax provider keeps failing with a retryable error" do
        let(:organization) { create(:organization, clickhouse_events_store: true, feature_flags: ["top_prio_wallet_stamping"]) }
        let(:customer) { create(:customer, organization:, awaiting_wallet_refresh: false) }
        let(:options) { (job_class == Customers::RefreshWalletJob) ? {wallet_ids: [wallet.id]} : {} }
        let(:wallet) { create(:wallet, customer:) }

        before do
          wallet
          allow(Customers::RefreshWalletsService).to receive(:call!).and_raise(Integrations::Aggregator::TimeoutError)
        end

        it "retries 6 times, then flags the customer for the next clock run and raises the error" do
          assert_performed_jobs(6, only: [job_class]) do
            expect { job_class.perform_later(customer, **options) }.to raise_error(Integrations::Aggregator::TimeoutError)
          end

          expect(customer.reload.awaiting_wallet_refresh).to be(true)
        end
      end

      it "gives up on throttling through a hook that unlocks only for the job whose lock is still its own" do
        job = job_class.new(customer)
        allow(job.lock_strategy).to receive(:unlock)

        job.release_uniqueness_lock

        if job_class == Customers::RefreshWalletJob
          expect(job.lock_strategy).to have_received(:unlock).once
        else
          expect(job.lock_strategy).not_to have_received(:unlock)
        end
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
