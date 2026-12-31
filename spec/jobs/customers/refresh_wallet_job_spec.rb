# frozen_string_literal: true

require "rails_helper"

RSpec.describe Customers::RefreshWalletJob do # rubocop:disable RSpec/MultipleDescribes
  before_all do
    create_default(:organization)
  end

  describe "queue routing" do
    let_it_be(:customer) { create(:customer) }

    context "when the customer's organization is in the dedicated list" do
      before { stub_const("Utils::DedicatedWorkerConfig::ORGANIZATION_IDS", [customer.organization_id]) }

      it "routes to the dedicated queue" do
        expect(described_class.new(customer).queue_name).to eq("dedicated_wallets")
      end
    end

    context "when the customer's organization is not in the dedicated list" do
      before { stub_const("Utils::DedicatedWorkerConfig::ORGANIZATION_IDS", ["some-other-org-id"]) }

      it "falls back to low_priority" do
        expect(described_class.new(customer).queue_name).to eq("low_priority")
      end
    end

    it_behaves_like "a configurable queue", "wallets", "SIDEKIQ_WALLETS", "low_priority" do
      let(:arguments) { customer }
    end

    context "when the dedicated list is empty" do
      before { stub_const("Utils::DedicatedWorkerConfig::ORGANIZATION_IDS", []) }

      it "falls back to low_priority" do
        expect(described_class.new(customer).queue_name).to eq("low_priority")
      end
    end
  end

  context "when the organization is deactivated" do
    include_context "with self-serve enabled"

    let(:customer) { create(:customer, organization: create(:organization, :deactivated), awaiting_wallet_refresh: false) }
    let(:wallet) { create(:wallet, customer:) }

    before { allow(Customers::RefreshWalletsService).to receive(:call!) }

    it "refreshes nothing and leaves the customer to the clock" do
      described_class.perform_now(customer, wallet_ids: [wallet.id])

      expect(Customers::RefreshWalletsService).not_to have_received(:call!)
      expect(customer.reload.awaiting_wallet_refresh).to be(true)
    end
  end

  describe "#perform" do
    subject { described_class.perform_now(customer, wallet_ids:) }

    let(:organization) { customer.organization }
    let(:result) { Customers::RefreshWalletsService::Result.new }
    let(:wallet_ids) { nil }

    before do
      allow(Customers::RefreshWalletsService).to receive(:call).with(customer:).and_return(result)
    end

    context "when customer is not awaiting wallet refresh" do
      let_it_be(:customer) { create(:customer, awaiting_wallet_refresh: false) }

      it "does not call the Customers::RefreshWalletsService service" do
        subject
        expect(Customers::RefreshWalletsService).not_to have_received(:call)
      end

      context "when wallet_ids are provided" do
        let(:wallet_ids) { create_list(:wallet, 2, customer:).map(&:id) }

        it "still refreshes the whole customer" do
          subject
          expect(Customers::RefreshWalletsService).to have_received(:call).with(customer:)
        end

        context "when a tax_error error_detail already exists" do
          let(:customer) { create(:customer, awaiting_wallet_refresh: false) }

          before { create(:error_detail, owner: customer, organization:, error_code: :tax_error) }

          it "refreshes nothing and flags the customer" do
            subject

            expect(Customers::RefreshWalletsService).not_to have_received(:call)
            expect(customer.reload.awaiting_wallet_refresh).to be(true)
          end
        end
      end
    end

    context "when customer is awaiting wallet refresh" do
      let_it_be(:customer) { create(:customer, awaiting_wallet_refresh: true) }

      context "when refresh customer's wallets succeeds" do
        it "calls the Customers::RefreshWalletsService service" do
          subject
          expect(Customers::RefreshWalletsService).to have_received(:call).with(customer:)
        end
      end

      context "when wallet_ids are provided" do
        let(:wallet_ids) { create_list(:wallet, 2, customer:).map(&:id) }

        it "refreshes the whole customer" do
          subject
          expect(Customers::RefreshWalletsService).to have_received(:call).with(customer:)
        end
      end

      context "when a tax_error error_detail already exists" do
        before do
          create(:error_detail, owner: customer, organization:, error_code: :tax_error)
        end

        it "does not call the Customers::RefreshWalletsService service" do
          subject
          expect(Customers::RefreshWalletsService).not_to have_received(:call)
        end
      end

      context "when refresh customer's wallets fails with a tax error" do
        let(:result) { Customers::RefreshWalletsService::Result.new.validation_failure!(errors: {tax_error: ["customerAddressCouldNotResolve"]}) }

        context "when the error is related to the customer's address" do
          it "creates a tax_error error_detail on the customer" do
            expect { subject }.to change { customer.error_details.tax_error.count }.by(1)
          end

          it "does not re-raise the error" do
            expect { subject }.not_to raise_error
          end
        end

        context "when the tax error is an unknown failure" do
          let(:result) { Customers::RefreshWalletsService::Result.new.validation_failure!(errors: {tax_error: ["failure"]}) }

          it "does not create an error_detail and re-raises the error" do
            expect { subject }.to raise_error(BaseService::ValidationFailure).and not_change { customer.error_details.count }
          end
        end
      end

      context "when refresh customer's wallets is throttled by the tax provider" do
        let(:error) do
          BaseService::TooManyProviderRequestsFailure.new(
            BaseService::Result.new,
            provider_name: :anrok,
            error: StandardError.new("too many requests")
          )
        end

        before do
          allow(Customers::RefreshWalletsService).to receive(:call).with(customer:).and_raise(error)
        end

        it "retries a bounded number of times then gives up without raising" do
          assert_performed_jobs(10, only: [described_class]) do
            expect { described_class.perform_later(customer) }.not_to raise_error
          end
        end

        context "when it is a top-up refresh of a customer not flagged before" do
          let(:customer) { create(:customer, awaiting_wallet_refresh: false) }
          let(:wallet) { create(:wallet, customer:) }

          before { wallet }

          it "flags the customer when giving up" do
            assert_performed_jobs(10, only: [described_class]) do
              expect { described_class.perform_later(customer, wallet_ids: [wallet.id]) }.not_to raise_error
            end

            expect(customer.reload.awaiting_wallet_refresh).to be(true)
          end
        end

        it "logs the give-up as one JSON object" do
          allow(Rails.logger).to receive(:warn).and_call_original

          assert_performed_jobs(10, only: [described_class]) { described_class.perform_later(customer) }

          expect(Rails.logger).to have_received(:warn).with(
            {
              message: "RefreshWalletJob reached max throttling retry attempts",
              job: "Customers::RefreshWalletJob",
              organization_id: customer.organization_id,
              customer_id: customer.id,
              provider: "anrok",
              executions: 10
            }.to_json
          )
        end

        context "with the uniqueness lock enforced" do
          around do |example|
            ActiveJob::Uniqueness.reset_manager!
            example.run
            described_class.unlock!(customer)
            ActiveJob::Uniqueness.test_mode!
          end

          it "releases the uniqueness lock when giving up" do
            assert_performed_jobs(10, only: [described_class]) do
              described_class.perform_later(customer)
            end

            expect { described_class.perform_later(customer) }.to change { enqueued_jobs.count }.by(1) # rubocop:disable RSpec/ExpectChange
          end
        end
      end

      context "when refresh customer's wallets times out on a wallet lock" do
        before do
          allow(Customers::RefreshWalletsService).to receive(:call).with(customer:)
            .and_raise(ActiveRecord::LockWaitTimeout, "PG::LockNotAvailable: canceling statement due to lock timeout")
        end

        it "retries the job, then raises the error" do
          assert_performed_jobs(6, only: [described_class]) do
            expect { described_class.perform_later(customer) }.to raise_error(ActiveRecord::LockWaitTimeout)
          end
        end

        context "when the lock is released before the retry" do
          before do
            allow(Customers::RefreshWalletsService).to receive(:call).with(customer:)
              .and_invoke(->(**) { raise ActiveRecord::LockWaitTimeout }, ->(**) { result })
          end

          it "retries the job once and does not raise" do
            assert_performed_jobs(2, only: [described_class]) do
              expect { described_class.perform_later(customer) }.not_to raise_error
            end
          end
        end

        context "with the uniqueness lock enforced" do
          around do |example|
            ActiveJob::Uniqueness.reset_manager!
            example.run
            described_class.unlock!(customer)
            ActiveJob::Uniqueness.test_mode!
          end

          # The last attempt runs outside an enqueue: an inline perform raising inside `perform_later` is
          # unlocked by the enqueue callback of the gem, which would hide whether the job released the lock.
          let(:last_attempt) { described_class.new(customer) }

          before do
            last_attempt.lock_strategy.lock(resource: last_attempt.lock_key, ttl: 60_000)
            # 5 of the 6 attempts of the shared retry are already used.
            last_attempt.exception_executions = {described_class::RETRIED_ERRORS.to_s => 5}
          end

          it "releases the uniqueness lock when the retries are used up" do
            expect { last_attempt.perform_now }.to raise_error(ActiveRecord::LockWaitTimeout)

            expect { described_class.perform_later(customer) }.to change { enqueued_jobs.count }.by(1) # rubocop:disable RSpec/ExpectChange
          end

          context "when flagging the customer times out as well" do
            before do
              create(:wallet, customer:)
              allow(customer).to receive(:flag_wallets_for_refresh).and_raise(ActiveRecord::LockWaitTimeout)
            end

            it "releases the uniqueness lock even when flagging the customer times out" do
              expect { last_attempt.perform_now }.to raise_error(ActiveRecord::LockWaitTimeout)

              expect { described_class.perform_later(customer) }.to change { enqueued_jobs.count }.by(1) # rubocop:disable RSpec/ExpectChange
            end
          end
        end

        context "when it is a top-up refresh of a customer not flagged before" do
          let(:customer) { create(:customer, awaiting_wallet_refresh: false) }
          let(:wallet) { create(:wallet, customer:) }

          before { wallet }

          it "flags the customer once the retries are used up, then raises the error" do
            assert_performed_jobs(6, only: [described_class]) do
              expect { described_class.perform_later(customer, wallet_ids: [wallet.id]) }.to raise_error(ActiveRecord::LockWaitTimeout)
            end

            expect(customer.reload.awaiting_wallet_refresh).to be(true)
          end

          context "when the customer has no active wallet" do
            let(:wallet) { create(:wallet, :terminated, customer:) }

            it "raises the error without flagging the customer" do
              assert_performed_jobs(6, only: [described_class]) do
                expect { described_class.perform_later(customer, wallet_ids: [wallet.id]) }.to raise_error(ActiveRecord::LockWaitTimeout)
              end

              expect(customer.reload.awaiting_wallet_refresh).to be(false)
            end
          end
        end
      end

      context "when refresh customer's wallets fails on a stale wallet" do
        before do
          allow(Customers::RefreshWalletsService).to receive(:call).with(customer:).and_raise(ActiveRecord::StaleObjectError)
        end

        context "when it is a top-up refresh of a customer not flagged before" do
          let(:customer) { create(:customer, awaiting_wallet_refresh: false) }
          let(:wallet) { create(:wallet, customer:) }

          before { wallet }

          it "flags the customer once the retries are used up, then raises the error" do
            assert_performed_jobs(6, only: [described_class]) do
              expect { described_class.perform_later(customer, wallet_ids: [wallet.id]) }.to raise_error(ActiveRecord::StaleObjectError)
            end

            expect(customer.reload.awaiting_wallet_refresh).to be(true)
          end
        end
      end

      context "when refresh customer's wallets fails with different transient errors" do
        before do
          errors = [ActiveRecord::LockWaitTimeout, ActiveRecord::StaleObjectError].cycle
          allow(Customers::RefreshWalletsService).to receive(:call).with(customer:) { raise errors.next }
        end

        it "shares one retry budget across the errors" do
          assert_performed_jobs(6, only: [described_class]) do
            expect { described_class.perform_later(customer) }.to raise_error(ActiveRecord::StaleObjectError) # 6th attempt of the lock, stale, lock... cycle
          end
        end
      end

      context "when refresh customer's wallets fails with a non-tax error" do
        let(:result) { Customers::RefreshWalletsService::Result.new.validation_failure!(errors: {other_error: ["something"]}) }

        it "re-raises the error" do
          expect { subject }.to raise_error(BaseService::ValidationFailure)
        end
      end

      context "with a Fonoa customer" do
        let(:customer) { create(:customer, awaiting_wallet_refresh:, country: "US") }
        let(:awaiting_wallet_refresh) { true }
        let(:wallet) { create(:wallet, customer:) }
        let(:integration) { create(:fonoa_integration, organization:) }
        let(:calculations_url) { "https://api-demo.fonoa.com/tax/v2/calculations" }
        let(:plan) { create(:plan, interval: "monthly") }
        let(:billable_metric) { create(:billable_metric, aggregation_type: "count_agg") }
        let(:subscription) { create(:subscription, plan:, customer:, started_at: 2.years.ago) }
        let(:mapping) do
          create(:fonoa_collection_mapping, integration:, mapping_type: :fallback_item, settings: {external_id: "fs_0504020000", external_name: "SaaS"})
        end
        let(:refusal) do
          "001: Error: customer_zip_code: Missing parameter | Label: lookup if customer zip is an army base | " \
            "Code: [usDigitalServiceLogic-usDigitalServiceLogic:26]"
        end
        # The answer of the demo host to the refusal, by default the one of a US customer without zip code.
        let(:answer) do
          code, message = refusal.split(": ", 2)
          {status: 400, body: {errors: [{message:, code:, type: "validation"}]}.to_json}
        end

        before do
          allow(Customers::RefreshWalletsService).to receive(:call).with(customer:).and_call_original
          wallet
          create(:fonoa_customer, integration:, customer:)
          mapping
          create(:standard_charge, plan:, billable_metric:, properties: {amount: "3"})
          create(:event, organization_id: customer.organization_id, subscription:, customer:, code: billable_metric.code, timestamp: Time.current, created_at: 1.hour.ago)
          stub_request(:post, calculations_url).to_return(answer)
        end

        it "records the refusal of the customer's address once and stops calling Fonoa" do
          expect { subject }.not_to raise_error
          expect(customer.error_details.tax_error.sole).to have_attributes(organization: customer.organization, error_code: "tax_error")
          expect(customer.error_details.tax_error.sole.details).to match(
            "tax_error" => "validation: #{refusal}",
            "backtrace" => be_an(Array),
            "error" => a_string_including("BaseService::ValidationFailure")
          )

          described_class.perform_now(customer.reload)

          expect(customer.error_details.tax_error.count).to eq(1)
          expect(WebMock).to have_requested(:post, calculations_url).once
        end

        context "when Fonoa has no tax rates for the customer's country" do
          let(:customer) { create(:customer, awaiting_wallet_refresh:, country: "KP") }
          let(:refusal) do
            "999: Error: ServiceTypeForCategoryLookup: No tax rates spec found for kp - federal | Label: lookup service type | " \
              "Code: [vatGstLogic-vatGstLogic:240]"
          end

          it "records the refusal once and stops calling Fonoa" do
            expect { subject }.not_to raise_error
            expect(customer.error_details.tax_error.sole.details["tax_error"]).to eq("validation: #{refusal}")

            described_class.perform_now(customer.reload)

            expect(customer.error_details.tax_error.count).to eq(1)
            expect(WebMock).to have_requested(:post, calculations_url).once
          end
        end

        context "when Lago refuses the address before the call" do
          {
            "a US zip code without 5 or 9 digits" => [{country: "US", zipcode: "ABC"}, "validation: customer.zip_code: Must have 5 or 9 digits"],
            "no country" => [{country: nil}, "validation: customer.country: Missing parameter"]
          }.each do |description, (address, tax_error)|
            context "when the customer has #{description}" do
              let(:customer) { create(:customer, awaiting_wallet_refresh:, **address) }

              it "records the refusal once without calling Fonoa" do
                expect { subject }.not_to raise_error
                expect(customer.error_details.tax_error.sole.details["tax_error"]).to eq(tax_error)

                described_class.perform_now(customer.reload)

                expect(customer.error_details.tax_error.count).to eq(1)
                expect(WebMock).not_to have_requested(:post, calculations_url)
              end
            end
          end
        end

        context "when it is a top-up refresh of a customer not flagged before" do
          let(:awaiting_wallet_refresh) { false }
          let(:wallet_ids) { [wallet.id] }

          it "records the tax error and flags the customer" do
            expect { subject }.not_to raise_error

            expect(customer.error_details.tax_error.count).to eq(1)
            expect(customer.reload.awaiting_wallet_refresh).to be(true)
          end
        end

        context "when the customer is renamed during the request" do
          before do
            stub_request(:post, calculations_url).to_return do
              Customer.find(customer.id).update!(name: "Acme")
              answer
            end
          end

          it "records the tax error" do
            expect { subject }.not_to raise_error

            expect(customer.error_details.tax_error.sole.details["tax_error"]).to eq("validation: #{refusal}")
          end
        end

        {billing: {city: "Lyon"}, shipping: {shipping_city: "Lyon"}}.each do |address, change|
          context "when the customer's #{address} address is edited during the request" do
            before do
              stub_request(:post, calculations_url).to_return do
                Customer.find(customer.id).update!(change)
                answer
              end
            end

            it "records nothing, as the refusal is about the previous address, and keeps the customer flagged" do
              expect { subject }.not_to raise_error

              expect(WebMock).to have_requested(:post, calculations_url).once
              expect(customer.error_details).to be_empty
              expect(customer.reload.awaiting_wallet_refresh).to be(true)
            end

            context "when it is a top-up refresh of a customer not flagged before" do
              let(:awaiting_wallet_refresh) { false }
              let(:wallet_ids) { [wallet.id] }

              it "records nothing and flags the customer" do
                expect { subject }.not_to raise_error

                expect(customer.error_details).to be_empty
                expect(customer.reload.awaiting_wallet_refresh).to be(true)
              end
            end
          end
        end

        context "when the fee has no tax category mapping" do
          let(:mapping) { nil }

          it "raises the error and records nothing" do
            expect { subject }.to raise_error(BaseService::ValidationFailure, /tax_category_code_missing/)

            expect(customer.error_details).to be_empty
          end
        end
      end
    end
  end

  describe "retry_on" do
    context "when the tax provider fails to answer the draft tax request" do
      let(:customer) { create(:customer, awaiting_wallet_refresh:) }
      let(:awaiting_wallet_refresh) { true }
      let(:wallet) do
        create(:wallet, customer:, balance_cents: 1000, credits_balance: 10.0, ongoing_balance_cents: 1000, credits_ongoing_balance: 10.0, rate_amount: 1)
      end
      let(:integration) { create(:anrok_integration, organization: customer.organization) }
      let(:plan) { create(:plan, interval: "monthly") }
      let(:billable_metric) { create(:billable_metric, aggregation_type: "count_agg") }
      let(:subscription) { create(:subscription, plan:, customer:, started_at: 2.years.ago) }

      before do
        wallet
        create(:anrok_customer, integration:, customer:)
        create(:standard_charge, plan:, billable_metric:, properties: {amount: "3"})
        create(:netsuite_collection_mapping, integration:, mapping_type: :fallback_item, settings: {external_id: "1", external_account_code: "11", external_name: ""})
        create(:event, organization_id: customer.organization_id, subscription:, customer:, code: billable_metric.code, timestamp: Time.current, created_at: 1.hour.ago)
      end

      # Fonoa is called without Nango: its transient error is covered with a Fonoa customer.
      (Integrations::Aggregator::BaseService.retryable_errors - [Integrations::Fonoa::TransientError]).each do |error_class|
        context "when the error is #{error_class.name.demodulize.underscore.humanize.downcase}" do
          before { stub_nango_action_failing_with(error_class) }

          it "retries the job, then raises the error without a tax error or a webhook and keeps the customer flagged" do
            assert_performed_jobs(6, only: [described_class]) do
              expect { described_class.perform_later(customer) }.to raise_error(error_class)
            end

            expect(customer.reload.awaiting_wallet_refresh).to be(true)
            expect(customer.error_details).to be_empty
            expect(SendWebhookJob).not_to have_been_enqueued
            expect(wallet.reload.ongoing_balance_cents).to eq(1000)
          end

          context "when it is a top-up refresh of a customer not flagged before" do
            let(:awaiting_wallet_refresh) { false }

            it "flags the customer once the retries are used up, then raises the error" do
              assert_performed_jobs(6, only: [described_class]) do
                expect { described_class.perform_later(customer, wallet_ids: [wallet.id]) }.to raise_error(error_class)
              end

              expect(customer.reload.awaiting_wallet_refresh).to be(true)
            end
          end
        end
      end

      context "when the customer has no active wallet" do
        let(:awaiting_wallet_refresh) { false }
        let(:wallet) { create(:wallet, :terminated, customer:) }

        before { stub_nango_action(status: 503, body: "") }

        it "raises the error without flagging the customer" do
          assert_performed_jobs(6, only: [described_class]) do
            expect { described_class.perform_later(customer, wallet_ids: [wallet.id]) }.to raise_error(Integrations::Aggregator::ServerError)
          end

          expect(customer.reload.awaiting_wallet_refresh).to be(false)
        end
      end

      context "when the provider answers with an HTTP 400" do
        before { stub_nango_action(status: 400, body: {error: {code: "bad_request", message: "Invalid input"}}.to_json) }

        it "does not retry and raises the tax error" do
          assert_performed_jobs(1, only: [described_class]) do
            expect { described_class.perform_later(customer) }.to raise_error(BaseService::ValidationFailure, /tax_error/)
          end

          expect(customer.reload.awaiting_wallet_refresh).to be(true)
        end
      end

      context "when the provider answers again on the retry" do
        before { stub_nango_action({status: 503, body: ""}, anrok_draft_taxes_answer(rate: 0.1)) }

        it "refreshes the wallets with the provider taxes and clears the flag" do
          assert_performed_jobs(2, only: [described_class]) do
            expect { described_class.perform_later(customer) }.not_to raise_error
          end

          wallet.reload
          expect(wallet.ongoing_usage_balance_cents).to eq(300 + 30) # 1 event x 3 usage fee + 10% provider tax
          expect(wallet.ongoing_balance_cents).to eq(1000 - 330) # balance - ongoing usage
          expect(wallet.credits_ongoing_balance).to eq(6.7) # 670 cents at rate 1
          expect(customer.reload.awaiting_wallet_refresh).to be(false)
        end
      end
    end

    context "when the customer is linked to Fonoa" do
      let(:customer) { create(:customer, awaiting_wallet_refresh:, country: "FR") }
      let(:awaiting_wallet_refresh) { true }
      let(:wallet) do
        create(:wallet, customer:, balance_cents: 1000, credits_balance: 10.0, ongoing_balance_cents: 1000, credits_ongoing_balance: 10.0, rate_amount: 1)
      end
      let(:integration) { create(:fonoa_integration, organization: customer.organization) }
      let(:plan) { create(:plan, interval: "monthly") }
      let(:billable_metric) { create(:billable_metric, aggregation_type: "count_agg") }
      let(:subscription) { create(:subscription, plan:, customer:, started_at: 2.years.ago) }
      let(:calculations_url) { "https://api-demo.fonoa.com/tax/v2/calculations" }
      # One event on a 3 EUR charge, taxed at 10 %.
      let(:calculation) do
        {
          data: {
            result: {
              total_net: "3.0",
              total_taxes: [{type: "indirect", tax_type: "VAT", amount: "0.3"}],
              items: [{id: "1", indirect_tax_amount: "0.3", tax_breakdown: [{name: "VAT", rate: "0.1", amount: "0.3", type: "vat"}]}]
            }
          }
        }
      end
      let(:calculation_answer) { {status: 200, body: calculation.to_json, headers: {"Content-Type" => "application/json"}} }

      before do
        wallet
        create(:fonoa_customer, integration:, customer:)
        create(:fonoa_collection_mapping, integration:, mapping_type: :fallback_item, settings: {external_id: "fs_0504020000", external_name: "SaaS"})
        create(:standard_charge, plan:, billable_metric:, properties: {amount: "3"})
        create(:event, organization_id: customer.organization_id, subscription:, customer:, code: billable_metric.code, timestamp: Time.current, created_at: 1.hour.ago)
        stub_request(:post, calculations_url).to_return(calculation_answer)
      end

      it "refreshes the wallets with the Fonoa taxes and clears the flag" do
        described_class.perform_now(customer)

        wallet.reload
        expect(wallet.ongoing_usage_balance_cents).to eq(300 + 30) # 1 event x 3 usage fee + 10% Fonoa tax
        expect(wallet.ongoing_balance_cents).to eq(1000 - 330) # balance - ongoing usage
        expect(customer.reload.awaiting_wallet_refresh).to be(false)
        expect(WebMock).to have_requested(:post, calculations_url).with { |request|
          JSON.parse(request.body).dig("transaction", "description") == "lago_draft"
        }.once
      end

      context "when Fonoa is down" do
        before { stub_request(:post, calculations_url).to_return(status: 503, body: "") }

        it "retries the job, then raises the error without a tax error or a webhook and keeps the customer flagged" do
          assert_performed_jobs(6, only: [described_class]) do
            expect { described_class.perform_later(customer) }.to raise_error(Integrations::Fonoa::TransientError)
          end

          expect(customer.reload.awaiting_wallet_refresh).to be(true)
          expect(customer.error_details).to be_empty
          expect(SendWebhookJob).not_to have_been_enqueued
          expect(wallet.reload.ongoing_balance_cents).to eq(1000)
        end

        context "when it is a top-up refresh of a customer not flagged before" do
          let(:awaiting_wallet_refresh) { false }

          it "flags the customer once the retries are used up, then raises the error" do
            assert_performed_jobs(6, only: [described_class]) do
              expect { described_class.perform_later(customer, wallet_ids: [wallet.id]) }.to raise_error(Integrations::Fonoa::TransientError)
            end

            expect(customer.reload.awaiting_wallet_refresh).to be(true)
          end
        end
      end

      context "when Fonoa answers again on the retry" do
        before { stub_request(:post, calculations_url).to_return({status: 503, body: ""}, calculation_answer) }

        it "refreshes the wallets with the Fonoa taxes" do
          assert_performed_jobs(2, only: [described_class]) do
            expect { described_class.perform_later(customer) }.not_to raise_error
          end

          expect(wallet.reload.ongoing_balance_cents).to eq(1000 - 330) # balance - ongoing usage
          expect(customer.reload.awaiting_wallet_refresh).to be(false)
        end
      end

      context "when Fonoa throttles the request" do
        before { stub_request(:post, calculations_url).to_return(status: 429, body: "") }

        it "retries the job, then gives up without raising and keeps the customer flagged" do
          assert_performed_jobs(10, only: [described_class]) do
            expect { described_class.perform_later(customer) }.not_to raise_error
          end

          expect(customer.reload.awaiting_wallet_refresh).to be(true)
          expect(wallet.reload.ongoing_balance_cents).to eq(1000)
          expect(wallet.reload.last_ongoing_balance_sync_at).to be_nil
        end

        context "when it is a top-up refresh of a customer not flagged before" do
          let(:awaiting_wallet_refresh) { false }

          it "flags the customer once the retries are used up, without raising" do
            assert_performed_jobs(10, only: [described_class]) do
              expect { described_class.perform_later(customer, wallet_ids: [wallet.id]) }.not_to raise_error
            end

            expect(customer.reload.awaiting_wallet_refresh).to be(true)
          end
        end
      end
    end
  end
end

# In its own group: the `before_all` transaction above would hide the customer from the editor thread.
RSpec.describe Customers::RefreshWalletJob, transaction: false do
  context "when an address edit commits only after the refusal" do
    let(:customer) { create(:customer, awaiting_wallet_refresh: false) }
    let(:wallet) { create(:wallet, customer:) }
    let(:saved) { Queue.new }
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

    before do
      wallet
      allow(Customers::RefreshWalletsService).to receive(:call!) do
        editor
        saved.pop(timeout: 5)
        Customers::RefreshWalletsService::Result.new
          .validation_failure!(errors: {tax_error: ["validation: customer.country: Invalid value"]})
          .raise_if_error!
      end
    end

    def job_waiting?(connection)
      connection.select_value("SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'").positive?
    end

    it "waits for the edit, records no tax error and flags the customer" do
      described_class.perform_now(customer, wallet_ids: [wallet.id])
      editor.join(5)

      expect(customer.reload.city).to eq("Lyon")
      expect(customer.error_details.count).to eq(0)
      expect(customer.awaiting_wallet_refresh).to be(true)
    end
  end
end

# In its own group: the `before_all` transaction above would hide the customer from the editor thread.
RSpec.describe Customers::RefreshWalletJob, transaction: false do
  context "when an address edit commits only after the refusal" do
    let(:customer) { create(:customer, awaiting_wallet_refresh: false) }
    let(:wallet) { create(:wallet, customer:) }
    let(:saved) { Queue.new }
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

    before do
      wallet
      allow(Customers::RefreshWalletsService).to receive(:call!) do
        editor
        saved.pop(timeout: 5)
        Customers::RefreshWalletsService::Result.new
          .validation_failure!(errors: {tax_error: ["validation: customer.country: Invalid value"]})
          .raise_if_error!
      end
    end

    def job_waiting?(connection)
      connection.select_value("SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'").positive?
    end

    it "waits for the edit, records no tax error and flags the customer" do
      described_class.perform_now(customer, wallet_ids: [wallet.id])
      editor.join(5)

      expect(customer.reload.city).to eq("Lyon")
      expect(customer.error_details.count).to eq(0)
      expect(customer.awaiting_wallet_refresh).to be(true)
    end
  end
end
