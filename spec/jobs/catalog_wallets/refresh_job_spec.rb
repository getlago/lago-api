# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::RefreshJob do
  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "EUR") }
  let(:contract) { create(:contract, organization:, customer:, awaiting_wallet_refresh:, started_at: Time.zone.parse("2027-01-01")) }
  let(:awaiting_wallet_refresh) { true }

  describe "queue routing" do
    context "when the contract's organization is in the dedicated list" do
      before { stub_const("Utils::DedicatedWorkerConfig::ORGANIZATION_IDS", [contract.organization_id]) }

      it "routes to the dedicated queue" do
        expect(described_class.new(contract).queue_name).to eq("dedicated_wallets")
      end
    end

    context "when the contract's organization is not in the dedicated list" do
      before { stub_const("Utils::DedicatedWorkerConfig::ORGANIZATION_IDS", ["some-other-org-id"]) }

      it "falls back to low_priority" do
        expect(described_class.new(contract).queue_name).to eq("low_priority")
      end
    end

    it_behaves_like "a configurable queue", "wallets", "SIDEKIQ_WALLETS", "low_priority" do
      let(:arguments) { contract }
    end

    context "when the dedicated list is empty" do
      before { stub_const("Utils::DedicatedWorkerConfig::ORGANIZATION_IDS", []) }

      it "falls back to low_priority" do
        expect(described_class.new(contract).queue_name).to eq("low_priority")
      end
    end
  end

  context "when the organization is deactivated" do
    include_context "with self-serve enabled"

    let(:organization) { create(:organization, :deactivated) }
    let(:awaiting_wallet_refresh) { false }

    before { allow(CatalogWallets::OngoingBalance::RefreshService).to receive(:call!) }

    it "refreshes nothing and leaves the contract to the clock" do
      described_class.perform_now(contract, wallet_ids: ["wallet"])

      expect(CatalogWallets::OngoingBalance::RefreshService).not_to have_received(:call!)
      expect(contract.reload.awaiting_wallet_refresh).to be(true)
    end
  end

  describe "uniqueness" do
    around do |example|
      ActiveJob::Uniqueness.reset_manager!
      example.run
      described_class.unlock!
      ActiveJob::Uniqueness.test_mode!
    end

    it "enqueues a ledger move's refresh while the contract's refresh holds its lock" do
      described_class.perform_later(contract)

      expect { described_class.perform_later(contract, wallet_ids: ["wallet-id"]) }.to change { enqueued_jobs.count }.by(1) # rubocop:disable RSpec/ExpectChange
    end

    it "drops a second refresh of the contract" do
      described_class.perform_later(contract)

      expect { described_class.perform_later(contract) }.not_to change { enqueued_jobs.count } # rubocop:disable RSpec/ExpectChange
    end
  end

  describe "#perform" do
    subject(:perform) { described_class.perform_now(contract) }

    let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: :count_agg) }
    let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:, balance_cents: 24_000) }
    let(:flags_at_refresh) { [] }

    before do
      travel_to(Time.zone.parse("2027-02-10 12:00:00"))
      product = create(:product, :metered, organization:, billable_metric:)
      rate_card = create(:rate_card, organization:, product:, billing_timing: :arrears, currency: "EUR")
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2027-01-01"), rate_properties: {"amount" => "150"})
      create(:contract_rate_card, organization:, contract:, rate_card:, effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1))
      create(:event, organization:, customer:, external_subscription_id: contract.external_id,
        code: billable_metric.code, timestamp: Time.zone.parse("2027-02-05"))
      create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, credit_amount_cents: 24_000)
    end

    def refresh_failing_with(error)
      allow(CatalogWallets::OngoingBalance::RefreshService).to receive(:call!) do
        flags_at_refresh << Contract.find(contract.id).awaiting_wallet_refresh
        yield if block_given?
        raise error
      end
    end

    context "when the contract is not awaiting a wallet refresh" do
      let(:awaiting_wallet_refresh) { false }

      before { allow(CatalogWallets::OngoingBalance::RefreshService).to receive(:call!).and_call_original }

      it "does not refresh the wallets" do
        perform

        expect(CatalogWallets::OngoingBalance::RefreshService).not_to have_received(:call!)
        expect(wallet.reload.last_ongoing_balance_sync_at).to be_nil
      end

      context "when a ledger move asks for its wallet" do
        subject(:perform) { described_class.perform_now(contract, wallet_ids: [wallet.id]) }

        it "refreshes the contract's wallets" do
          perform

          expect(CatalogWallets::OngoingBalance::RefreshService).to have_received(:call!).with(contract:)
          expect(wallet.reload.last_ongoing_balance_sync_at).to eq(Time.current)
        end
      end
    end

    context "when the customer has a tax error" do
      before do
        create(:error_detail, owner: customer, organization:, error_code: :tax_error)
        allow(CatalogWallets::OngoingBalance::RefreshService).to receive(:call!).and_call_original
      end

      it "does not refresh the wallets and keeps the flag" do
        perform

        expect(CatalogWallets::OngoingBalance::RefreshService).not_to have_received(:call!)
        expect(contract.reload.awaiting_wallet_refresh).to be(true)
      end

      context "when a ledger move asks for its wallet" do
        subject(:perform) { described_class.perform_now(contract, wallet_ids: [wallet.id]) }

        it "does not refresh the wallets" do
          perform

          expect(CatalogWallets::OngoingBalance::RefreshService).not_to have_received(:call!)
        end
      end
    end

    context "when another customer of the organization has a tax error" do
      before { create(:error_detail, owner: create(:customer, organization:), organization:, error_code: :tax_error) }

      it "clears the flag and writes the wallet's ongoing balance" do
        perform

        expect(contract.reload.awaiting_wallet_refresh).to be(false)
        expect(wallet.reload.ongoing_balance_cents).to eq(24_000 - 15_000) # one event on the 150 EUR metered card
      end
    end

    context "when the customer has an error detail that is not a tax error" do
      before { create(:error_detail, owner: customer, organization:, error_code: :invoice_generation_error) }

      it "clears the flag and writes the wallet's ongoing balance" do
        perform

        expect(contract.reload.awaiting_wallet_refresh).to be(false)
        expect(wallet.reload).to have_attributes(
          ongoing_balance_cents: 24_000 - 15_000, # one event on the 150 EUR metered card
          last_ongoing_balance_sync_at: Time.current
        )
      end
    end

    context "when the contract is awaiting a wallet refresh" do
      it "clears the flag and writes the wallet's ongoing balance" do
        perform

        expect(contract.reload.awaiting_wallet_refresh).to be(false)
        expect(wallet.reload).to have_attributes(
          ongoing_balance_cents: 24_000 - 15_000, # one event on the 150 EUR metered card
          last_ongoing_balance_sync_at: Time.current
        )
      end

      context "when the refresh reads the flag" do
        let(:flag_during_refresh) { [] }

        before do
          allow(CatalogWallets::OngoingBalance::RefreshService).to receive(:call!).and_wrap_original do |original, **arguments|
            flag_during_refresh << Contract.find(contract.id).awaiting_wallet_refresh
            original.call(**arguments)
          end
        end

        it "finds it still set" do
          perform

          expect(flag_during_refresh).to eq([true])
        end
      end
    end

    context "when the tax provider cannot resolve the customer's address" do
      let(:error) do
        BaseService::Result.new.third_party_failure!(
          third_party: "anrok",
          error_code: "validationError",
          error_message: Integrations::Aggregator::Taxes::BaseService::CUSTOMER_ADDRESS_INVALID
        ).error
      end

      let(:edit) { {} }

      before { refresh_failing_with(error) { Customer.find(customer.id).update!(edit) } }

      it "creates a tax error on the customer without raising and keeps the contract flagged" do
        expect { perform }.to change { customer.error_details.tax_error.count }.by(1)

        expect(customer.error_details.tax_error.sole).to have_attributes(organization: contract.organization, error_code: "tax_error")
        expect(customer.error_details.tax_error.sole.details).to match(
          "tax_error" => Integrations::Aggregator::Taxes::BaseService::CUSTOMER_ADDRESS_INVALID,
          "error" => error.inspect.to_json,
          "backtrace" => be_an(Array)
        )
        expect(contract.reload.awaiting_wallet_refresh).to be(true)
      end

      {billing: {city: "Lyon"}, shipping: {shipping_city: "Lyon"}}.each do |address, change|
        context "when the customer's #{address} address is edited during the request" do
          let(:edit) { change }

          it "creates no tax error, as the refusal is about the previous address, and keeps the contract flagged" do
            expect { perform }.not_to change { customer.error_details.count }

            expect(contract.reload.awaiting_wallet_refresh).to be(true)
          end
        end
      end

      context "when the customer is renamed during the request" do
        let(:edit) { {name: "Acme"} }

        it "creates the tax error" do
          expect { perform }.to change { customer.error_details.tax_error.count }.by(1)
        end
      end

      context "when an address edit commits only after the refusal", transaction: false do
        let(:editor) do
          Thread.new do
            ApplicationRecord.connection_pool.with_connection do |connection|
              ApplicationRecord.transaction do
                Customer.find(customer.id).update!(city: "Lyon")
                saved << true
                100.times { job_waiting?(connection) ? break : sleep(0.02) }
              end
            end
          end
        end
        let(:saved) { Queue.new }

        before do
          refresh_failing_with(error) do
            editor
            saved.pop(timeout: 5)
          end
        end

        def job_waiting?(connection)
          connection.select_value("SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'").positive?
        end

        it "waits for the edit and creates no tax error" do
          perform
          editor.join(5)

          expect(customer.reload.city).to eq("Lyon")
          expect(customer.error_details.count).to eq(0)
          expect(contract.reload.awaiting_wallet_refresh).to be(true)
        end
      end

      context "when the tax error cannot be created" do
        before { allow(ErrorDetails::CreateService).to receive(:call!).and_raise(StandardError) }

        it "keeps the contract flagged" do
          expect { perform }.to raise_error(StandardError)

          expect(contract.reload.awaiting_wallet_refresh).to be(true)
          expect(customer.error_details.tax_error.count).to eq(0)
        end
      end

      context "when an address change deletes the tax error", :premium do
        it "lets the clock refresh the contract again" do
          perform
          expect { Clock::RefreshContractWalletsOngoingBalanceJob.perform_now }.not_to have_enqueued_job(described_class)

          customer.error_details.tax_error.delete_all

          expect { Clock::RefreshContractWalletsOngoingBalanceJob.perform_now }.to have_enqueued_job(described_class).with(contract)
        end
      end
    end

    context "when the tax provider answers customerAddressCouldNotResolve through the real tax step" do
      let(:integration) { create(:anrok_integration, organization:) }

      before do
        create(:anrok_customer, integration:, customer:)
        create(:netsuite_collection_mapping, integration:, mapping_type: :fallback_item,
          settings: {external_id: "1", external_account_code: "11", external_name: ""})

        body = JSON.parse(File.read(Rails.root.join("spec/fixtures/integration_aggregator/taxes/invoices/failure_response.json")))
        body["failedInvoices"].first["validation_errors"] = {"type" => Integrations::Aggregator::Taxes::BaseService::CUSTOMER_ADDRESS_INVALID}
        stub_request(:post, "https://api.nango.dev/action/trigger").to_return(body: body.to_json)
      end

      it "creates the customer's tax error without raising and keeps the contract flagged" do
        expect { perform }.not_to raise_error

        expect(contract.reload.awaiting_wallet_refresh).to be(true)
        expect(customer.error_details.tax_error.sole.details["tax_error"]).to include("customerAddressCouldNotResolve")
      end

      context "when the provider times out" do
        before { stub_request(:post, "https://api.nango.dev/action/trigger").to_raise(Net::ReadTimeout) }

        it "retries the job, then raises with the contract flagged and no sync written" do
          assert_performed_jobs(6, only: [described_class]) do
            expect { described_class.perform_later(contract) }.to raise_error(Integrations::Aggregator::TimeoutError)
          end

          expect(contract.reload.awaiting_wallet_refresh).to be(true)
          expect(wallet.reload.last_ongoing_balance_sync_at).to be_nil
        end

        context "when a ledger move's refresh runs on a contract another refresh unflagged" do
          let(:awaiting_wallet_refresh) { false }

          it "leaves the contract flagged for the clock" do
            assert_performed_jobs(6, only: [described_class]) do
              expect { described_class.perform_later(contract, wallet_ids: [wallet.id]) }.to raise_error(Integrations::Aggregator::TimeoutError)
            end

            expect(contract.reload.awaiting_wallet_refresh).to be(true)
          end
        end
      end

      context "when the provider throttles the request" do
        before do
          allow(Throttling).to receive(:for).with(:anrok).and_return(instance_double(Throttling::Base, check: false))
        end

        it "retries the job, then gives up without raising, with the contract flagged and no sync written" do
          assert_performed_jobs(10, only: [described_class]) do
            expect { described_class.perform_later(contract) }.not_to raise_error
          end

          expect(contract.reload.awaiting_wallet_refresh).to be(true)
          expect(wallet.reload.last_ongoing_balance_sync_at).to be_nil
        end

        context "when a ledger move's refresh runs on a contract another refresh unflagged" do
          let(:awaiting_wallet_refresh) { false }

          it "leaves the contract flagged for the clock" do
            assert_performed_jobs(10, only: [described_class]) do
              expect { described_class.perform_later(contract, wallet_ids: [wallet.id]) }.not_to raise_error
            end

            expect(contract.reload.awaiting_wallet_refresh).to be(true)
          end
        end
      end
    end

    context "when the customer is linked to Fonoa" do
      let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "EUR", country: "FR") }
      let(:integration) { create(:fonoa_integration, organization:) }
      let(:calculations_url) { "https://api-demo.fonoa.com/tax/v2/calculations" }
      let(:mapping) do
        create(:fonoa_collection_mapping, integration:, mapping_type: :fallback_item, settings: {external_id: "fs_0504020000", external_name: "SaaS"})
      end
      # One event on the 150 EUR card, taxed at 10 %.
      let(:calculation) do
        {
          data: {
            result: {
              total_net: "150.0",
              total_taxes: [{type: "indirect", tax_type: "VAT", amount: "15.0"}],
              items: [{id: "1", indirect_tax_amount: "15.0", tax_breakdown: [{name: "VAT", rate: "0.1", amount: "15.0", type: "vat"}]}]
            }
          }
        }
      end

      before do
        create(:fonoa_customer, integration:, customer:)
        mapping
        stub_request(:post, calculations_url)
          .to_return(status: 200, body: calculation.to_json, headers: {"Content-Type" => "application/json"})
      end

      it "refreshes the wallet with the Fonoa taxes and clears the flag" do
        perform

        expect(wallet.reload.ongoing_balance_cents).to eq(24_000 - 16_500) # balance - (1 event x 150 usage fee + 10% Fonoa tax)
        expect(contract.reload.awaiting_wallet_refresh).to be(false)
        expect(WebMock).to have_requested(:post, calculations_url).with { |request|
          JSON.parse(request.body).dig("transaction", "description") == "lago_draft"
        }.once
      end

      context "when Fonoa is down" do
        before { stub_request(:post, calculations_url).to_return(status: 503, body: "") }

        it "retries the job, then raises with the contract flagged and no sync written" do
          assert_performed_jobs(6, only: [described_class]) do
            expect { described_class.perform_later(contract) }.to raise_error(Integrations::Fonoa::TransientError)
          end

          expect(contract.reload.awaiting_wallet_refresh).to be(true)
          expect(wallet.reload.last_ongoing_balance_sync_at).to be_nil
        end
      end

      context "when Fonoa throttles the request" do
        before { stub_request(:post, calculations_url).to_return(status: 429, body: "") }

        it "retries the job, then gives up without raising, with the contract flagged and no sync written" do
          assert_performed_jobs(10, only: [described_class]) do
            expect { described_class.perform_later(contract) }.not_to raise_error
          end

          expect(contract.reload.awaiting_wallet_refresh).to be(true)
          expect(wallet.reload.last_ongoing_balance_sync_at).to be_nil
        end
      end

      context "when Fonoa refuses the customer's address" do
        before do
          stub_request(:post, calculations_url)
            .to_return(status: 400, body: {errors: [{field: "customer.country", message: "Invalid value"}]}.to_json)
        end

        it "records the refusal once and stops calling Fonoa" do
          expect { perform }.not_to raise_error
          expect(customer.error_details.tax_error.sole.details["tax_error"]).to eq("validation: customer.country: Invalid value")

          described_class.perform_now(contract.reload)

          expect(customer.error_details.tax_error.count).to eq(1)
          expect(contract.reload.awaiting_wallet_refresh).to be(true)
          expect(WebMock).to have_requested(:post, calculations_url).once
        end
      end

      context "when the fee has no tax category mapping" do
        let(:mapping) { nil }

        it "raises the error and records nothing" do
          expect { perform }.to raise_error(BaseService::ThirdPartyFailure, /tax_category_code_missing/)

          expect(customer.error_details).to be_empty
        end
      end
    end

    context "when a second ledger move lands while the first one's refresh ends" do
      let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
      let(:awaiting_wallet_refresh) { false }
      let(:first_top_up) { create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, credit_amount_cents: 1_000) }
      let(:second_top_up) { create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, credit_amount_cents: 1_000) }

      around do |example|
        ActiveJob::Uniqueness.reset_manager!
        example.run
        described_class.unlock!
        ActiveJob::Uniqueness.test_mode!
      end

      before do
        second_top_up
        # The refresh checks the threshold once its balances are committed, so the move lands after them.
        allow(CatalogWallets::ThresholdTopUpService).to receive(:call) do
          CatalogWallets::Ledger::SettleService.call!(wallet_transaction: second_top_up) if second_top_up.reload.pending?
        end
        CatalogWallets::Ledger::SettleService.call!(wallet_transaction: first_top_up)
        perform_enqueued_jobs(only: described_class)
      end

      it "leaves the contract flagged, as the second refresh is dropped by the first one's lock" do
        expect(wallet.reload).to have_attributes(balance_cents: 26_000, ongoing_balance_cents: 25_000 - 15_000)
        expect(described_class).not_to have_been_enqueued
        expect(contract.reload.awaiting_wallet_refresh).to be(true)
      end

      it "includes the second move in the clock's refresh" do
        described_class.perform_now(contract.reload)

        expect(wallet.reload.ongoing_balance_cents).to eq(26_000 - 15_000) # both top-ups, less one event on the 150 EUR card
      end
    end

    context "when the worker shuts down during the refresh" do
      before { refresh_failing_with(Sidekiq::Shutdown) }

      it "raises with the contract flagged" do
        expect { perform }.to raise_error(Sidekiq::Shutdown)

        expect(flags_at_refresh).to eq([true])
        expect(contract.reload.awaiting_wallet_refresh).to be(true)
      end
    end

    context "when the tax provider refuses for another reason" do
      before do
        result = BaseService::Result.new.third_party_failure!(third_party: "anrok", error_code: "validationError", error_message: "invalid product")
        refresh_failing_with(result.error)
      end

      it "keeps the contract flagged and raises" do
        expect { perform }.to raise_error(BaseService::ThirdPartyFailure).and not_change { customer.error_details.count }

        expect(contract.reload.awaiting_wallet_refresh).to be(true)
      end
    end

    described_class::RETRIED_ERRORS.each do |error_class|
      context "when the refresh raises #{error_class.name.demodulize}" do
        let(:error) do
          if error_class <= LagoHttpClient::HttpError
            error_class.new("bad gateway", "https://api.nango.dev/action/trigger")
          elsif error_class == Integrations::Aggregator::RequestLimitError
            error_class.new(LagoHttpClient::HttpError.new(429, "limit", "https://api.nango.dev/action/trigger"))
          elsif error_class == Integrations::Fonoa::TransientError
            error_class.new("Fonoa answered 503", http_status: 503)
          else
            error_class.new
          end
        end

        before { refresh_failing_with(error) }

        it "retries the job, then raises with the contract flagged" do
          assert_performed_jobs(6, only: [described_class]) do
            expect { described_class.perform_later(contract) }.to raise_error(error_class)
          end

          expect(flags_at_refresh).to eq([true] * 6)
          expect(contract.reload.awaiting_wallet_refresh).to be(true)
        end
      end
    end

    context "when the refresh fails with different transient errors" do
      before do
        errors = [ActiveRecord::LockWaitTimeout, Integrations::Aggregator::TimeoutError].cycle
        allow(CatalogWallets::OngoingBalance::RefreshService).to receive(:call!) { raise errors.next }
      end

      it "shares one retry budget across the errors" do
        assert_performed_jobs(6, only: [described_class]) do
          expect { described_class.perform_later(contract) }.to raise_error(Integrations::Aggregator::TimeoutError)
        end
      end
    end

    context "when the failed refresh could not flag the contract again" do
      before do
        attempts = [
          -> { raise ActiveRecord::LockWaitTimeout.tap { Contract.find(contract.id).update_awaiting_wallet_refresh!(false) } },
          -> { CatalogWallets::OngoingBalance::RefreshService.call(contract:) }
        ].each
        allow(CatalogWallets::OngoingBalance::RefreshService).to receive(:call!) { attempts.next.call }
      end

      it "still refreshes the wallets on the retry" do
        assert_performed_jobs(2, only: [described_class]) { described_class.perform_later(contract) }

        expect(wallet.reload.ongoing_balance_cents).to eq(24_000 - 15_000) # one event on the 150 EUR metered card
      end
    end

    context "when a lock timeout uses up the retries" do
      # The last attempt runs outside an enqueue: an inline perform raising inside `perform_later` is
      # unlocked by the enqueue callback of the gem, which would hide whether the job released the lock.
      let(:last_attempt) { described_class.new(contract) }

      around do |example|
        ActiveJob::Uniqueness.reset_manager!
        example.run
        described_class.unlock!(contract)
        ActiveJob::Uniqueness.test_mode!
      end

      before do
        refresh_failing_with(ActiveRecord::LockWaitTimeout) { Contract.find(contract.id).update_awaiting_wallet_refresh!(false) }
        last_attempt.lock_strategy.lock(resource: last_attempt.lock_key, ttl: 60_000)
        # 5 of the 6 attempts of the shared retry are already used.
        last_attempt.exception_executions = {described_class::RETRIED_ERRORS.to_s => 5}
      end

      it "flags the contract again and raises" do
        expect { last_attempt.perform_now }.to raise_error(ActiveRecord::LockWaitTimeout)

        expect(contract.reload.awaiting_wallet_refresh).to be(true)
      end

      it "releases the uniqueness lock" do
        expect { last_attempt.perform_now }.to raise_error(ActiveRecord::LockWaitTimeout)

        expect { described_class.perform_later(contract) }.to change { enqueued_jobs.count }.by(1) # rubocop:disable RSpec/ExpectChange
      end

      context "when flagging the contract times out as well" do
        before { allow(contract).to receive(:update_awaiting_wallet_refresh!).and_raise(ActiveRecord::LockWaitTimeout) }

        it "releases the uniqueness lock" do
          expect { last_attempt.perform_now }.to raise_error(ActiveRecord::LockWaitTimeout)

          expect { described_class.perform_later(contract) }.to change { enqueued_jobs.count }.by(1) # rubocop:disable RSpec/ExpectChange
        end
      end
    end

    context "when the refresh cannot acquire the lock" do
      before { refresh_failing_with(BaseLockService::FailedToAcquireLock.new("customer-1-catalog_wallet")) }

      it "retries the job, then raises with the contract flagged" do
        assert_performed_jobs(ApplicationJob::MAX_LOCK_RETRY_ATTEMPTS, only: [described_class]) do
          expect { described_class.perform_later(contract) }.to raise_error(BaseLockService::FailedToAcquireLock)
        end

        expect(flags_at_refresh).to eq([true] * ApplicationJob::MAX_LOCK_RETRY_ATTEMPTS)
        expect(contract.reload.awaiting_wallet_refresh).to be(true)
      end
    end

    context "when the tax provider throttles the refresh" do
      let(:error) { BaseService::ThrottlingError.new(provider_name: :anrok) }

      before do
        refresh_failing_with(error)
        allow(Rails.logger).to receive(:warn).and_call_original
      end

      it "retries a bounded number of times, then gives up with a warning and the contract flagged" do
        assert_performed_jobs(10, only: [described_class]) do
          expect { described_class.perform_later(contract) }.not_to raise_error
        end

        expect(Rails.logger).to have_received(:warn).with(
          {
            message: "CatalogWallets::RefreshJob reached max throttling retry attempts",
            job: "CatalogWallets::RefreshJob",
            organization_id: contract.organization_id,
            contract_id: contract.id,
            provider: "anrok",
            executions: 10
          }.to_json
        )
        expect(flags_at_refresh).to eq([true] * 10)
        expect(contract.reload.awaiting_wallet_refresh).to be(true)
      end

      context "with the uniqueness lock enforced" do
        around do |example|
          ActiveJob::Uniqueness.reset_manager!
          example.run
          described_class.unlock!(contract)
          ActiveJob::Uniqueness.test_mode!
        end

        it "releases the uniqueness lock when giving up" do
          assert_performed_jobs(10, only: [described_class]) do
            described_class.perform_later(contract)
          end

          expect { described_class.perform_later(contract) }.to change { enqueued_jobs.count }.by(1) # rubocop:disable RSpec/ExpectChange
        end
      end
    end
  end
end
