# frozen_string_literal: true

RSpec.describe Customers::RefreshWalletsService do
  describe "#call" do
    subject(:result) { described_class.call(customer:, include_generating_invoices:) }

    let(:include_generating_invoices) { false }
    let(:first_usage_properties) { {} }
    let(:subscriptions) do
      [
        create(:subscription, organization:, customer:, started_at: Time.zone.now - 2.years),
        create(:subscription, organization:, customer:, started_at: Time.zone.now - 1.year)
      ]
    end
    let(:customer) { create(:customer, awaiting_wallet_refresh: true) }

    let_it_be(:organization) { create_default(:organization) }
    let_it_be(:billable_metric) { create_default(:billable_metric, aggregation_type: "count_agg") }
    let_it_be(:pay_in_advance_billable_metric) { create_default(:billable_metric, aggregation_type: "count_agg") }

    before do
      create(
        :wallet,
        customer:,
        balance_cents: 1000,
        ongoing_balance_cents: 1000,
        ongoing_usage_balance_cents: 0,
        credits_balance: 10.0,
        credits_ongoing_balance: 10.0,
        credits_ongoing_usage_balance: 0
      )

      create(:wallet, :terminated, customer:)

      subscriptions.map(&:plan).uniq.each do |plan|
        create(
          :standard_charge,
          plan:,
          billable_metric:,
          properties: {amount: "3", presentation_group_keys: [{value: "cloud"}]}
        )

        create(
          :standard_charge,
          plan:,
          billable_metric: pay_in_advance_billable_metric,
          properties: {amount: "1", presentation_group_keys: [{value: "region"}]},
          pay_in_advance: true,
          invoiceable: true
        )
      end

      create_pair(
        :event,
        organization:,
        subscription: subscriptions.first,
        customer:,
        code: billable_metric.code,
        properties: first_usage_properties
      )

      create(
        :event,
        organization:,
        subscription: subscriptions.second,
        customer:,
        code: billable_metric.code
      )

      create(
        :event,
        organization:,
        subscription: subscriptions.second,
        customer:,
        code: pay_in_advance_billable_metric.code
      )
    end

    it "calls Wallets::Balance::RefreshOngoingUsageService for each active wallet" do
      allow(Wallets::Balance::RefreshOngoingUsageService).to receive(:call!).and_call_original

      subject

      expect(Wallets::Balance::RefreshOngoingUsageService)
        .to have_received(:call!)
        .exactly(customer.wallets.active.count).times
    end

    it "refreshes the wallet balances" do
      expect(result).to be_success
      expect(result.wallets).to match_array(customer.wallets.active)

      wallet = result.wallets.first
      expect(wallet.ongoing_usage_balance_cents).to eq 900
      expect(wallet.credits_ongoing_usage_balance).to eq 9.0
      expect(wallet.ongoing_balance_cents).to eq 100
      expect(wallet.credits_ongoing_balance).to eq 1.0
    end

    it "keeps the per-metric split empty when the organization streams nothing, so its wallets get no extra write" do
      expect(result.wallets.first.ongoing_billable_metric_amounts).to eq({})
    end

    context "when the organization streams nothing" do
      before { allow(Wallets::Balance::AllocateOngoingUsageByWalletsService).to receive(:call!).and_call_original }

      it "does not ask for the per-metric split, keeping the refresh as cheap as before" do
        result

        expect(Wallets::Balance::AllocateOngoingUsageByWalletsService)
          .to have_received(:call!).with(hash_including(with_billable_metric_amounts: false))
      end
    end

    context "when the organization streams usage" do
      before { create(:kinesis_destination, organization:) }

      it "records what the wallet absorbs per subscription, period and billable metric, net of what pay in advance already billed" do
        period = Time.current.beginning_of_month.utc.iso8601

        expect(result.wallets.first.ongoing_billable_metric_amounts).to eq({
          subscriptions.first.id => {period => {billable_metric.id => 600}},
          subscriptions.second.id => {period => {billable_metric.id => 300}}
        })
      end

      context "when two subscriptions share a plan" do
        let(:shared_plan) { create(:plan, organization:) }
        let(:first_usage_properties) { {"region" => "eu"} }
        let(:subscriptions) do
          [
            create(:subscription, :calendar, organization:, customer:, plan: shared_plan, started_at: 2.years.ago),
            create(:subscription, :anniversary, organization:, customer:, plan: shared_plan,
              started_at: Time.utc(2025, 1, 10), subscription_at: Time.utc(2025, 1, 10)),
            create(:subscription, :calendar, organization:, customer:, plan: create(:plan, organization:), started_at: 3.years.ago)
          ]
        end

        around { |example| travel_to(Time.utc(2026, 1, 21, 12)) { example.run } }

        before do
          region = create(:billable_metric_filter, billable_metric:, key: "region", values: %w[eu us])
          charge = shared_plan.charges.find_by!(billable_metric:)
          charge_filter = create(:charge_filter, charge:, properties: {amount: "1"})
          create(:charge_filter_value, charge_filter:, billable_metric_filter: region, values: ["eu"])
          create(:event, organization:, customer:, subscription: subscriptions.third, code: billable_metric.code, properties: first_usage_properties)
          create(:event, organization:, customer:, subscription: subscriptions.second, code: billable_metric.code, timestamp: Time.utc(2026, 1, 5))
        end

        it "loads each plan's charge graph once and computes usage in each subscription's own window" do
          instantiated = Hash.new(0)
          subscriber = ->(*, payload) { instantiated[payload[:class_name]] += payload[:record_count] }
          ActiveSupport::Notifications.subscribed(subscriber, "instantiation.active_record") { result }

          expect(result).to be_success
          expect(instantiated.slice("Charge", "ChargeFilter", "ChargeFilterValue")).to eq(
            "Charge" => 4, "ChargeFilter" => 1, "ChargeFilterValue" => 1
          )
          wallet = result.wallets.sole
          expect(wallet.ongoing_usage_balance_cents).to eq(2 * 100 + 300 + 300) # two filtered units and one standard unit on each other subscription
          expect(wallet.ongoing_billable_metric_amounts).to eq({
            subscriptions.first.id => {"2026-01-01T00:00:00Z" => {billable_metric.id => 200}},
            subscriptions.second.id => {"2026-01-10T00:00:00Z" => {billable_metric.id => 300}},
            subscriptions.third.id => {"2026-01-01T00:00:00Z" => {billable_metric.id => 300}}
          })
        end
      end
    end

    it "marks customer as not awaiting wallet refresh" do
      expect { subject }.to change(customer, :awaiting_wallet_refresh).from(true).to(false)
    end

    describe "streaming the refreshed usage" do
      it "does not enqueue when the organization has no destination" do
        expect { result }.not_to have_enqueued_job(DeliverEventJob)
      end

      context "when the organization has a destination for the event" do
        before { create(:kinesis_destination, organization:) }

        it "enqueues the delivery" do
          expect { result }.to have_enqueued_job(DeliverEventJob)
            .with("customer_usage.refreshed.v1", customer)
        end

        it "enqueues one job per event type the destination subscribes to" do
          expect { result }.to have_enqueued_job(DeliverEventJob)
            .with("customer_full_usage.refreshed.v1", customer)
        end

        it "enqueues nothing when the wrapping transaction rolls back" do
          expect do
            ActiveRecord::Base.transaction do
              described_class.call(customer:, include_generating_invoices:)
              raise ActiveRecord::Rollback
            end
          end.not_to have_enqueued_job(DeliverEventJob)
        end
      end

      context "when running on a worker, where the producer has an AWS identity" do
        let(:delivery) { instance_double(BaseResult) }

        before do
          create(:kinesis_destination, organization:)
          allow(Sidekiq).to receive(:server?).and_return(true)
          allow(EventDestinations::CustomerUsage::RefreshedService).to receive(:call).and_return(delivery)
        end

        it "produces the current usage inline, reusing the usage it already computed" do
          allow(Invoices::CustomerUsageService).to receive(:call!).and_call_original

          result

          expect(EventDestinations::CustomerUsage::RefreshedService).to have_received(:call) do |object:, usages:|
            expect(object).to eq(customer)
            expect(usages.keys).to match_array(customer.active_subscriptions)
            expect(usages.values).to all(be_a(SubscriptionUsage))
          end
        end

        it "computes the usage once per subscription rather than twice" do
          allow(Invoices::CustomerUsageService).to receive(:call!).and_call_original

          result

          expect(Invoices::CustomerUsageService).to have_received(:call!).exactly(customer.active_subscriptions.count).times
        end

        it "still enqueues the full usage delivery, which cannot reuse this computation" do
          expect { result }.to have_enqueued_job(DeliverEventJob)
            .with("customer_full_usage.refreshed.v1", customer)
        end

        it "does not enqueue the current usage delivery" do
          expect { result }.not_to have_enqueued_job(DeliverEventJob)
            .with("customer_usage.refreshed.v1", customer)
        end

        it "produces nothing when the wrapping transaction rolls back" do
          ActiveRecord::Base.transaction do
            described_class.call(customer:, include_generating_invoices:)
            raise ActiveRecord::Rollback
          end

          expect(EventDestinations::CustomerUsage::RefreshedService).not_to have_received(:call)
        end

        # The refresh asks the same rows which types are streamed and whether it may produce them
        # here. It runs on every customer of every cycle, so those answers come from one read.
        it "reads the destinations once, however many questions it asks of them" do
          queries = 0
          subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
            queries += 1 if payload[:sql].include?("streaming_destinations")
          end

          begin
            result
          ensure
            ActiveSupport::Notifications.unsubscribe(subscriber)
          end

          expect(queries).to eq(1)
        end
      end

      context "when the worker cannot obtain credentials for the destination" do
        before do
          create(:kinesis_destination, organization:)
          allow(Sidekiq).to receive(:server?).and_return(true)
          allow(EventDestinations::CustomerUsage::RefreshedService).to receive(:call)
          allow(Lago::Kinesis::Producer).to receive(:credentials_available?).and_return(false)
        end

        it "hands the delivery to the streaming worker rather than losing it" do
          expect { result }.to have_enqueued_job(DeliverEventJob)
            .with("customer_usage.refreshed.v1", customer)
        end

        it "does not attempt the inline produce again, so the timeout is paid once" do
          result

          expect(EventDestinations::CustomerUsage::RefreshedService).not_to have_received(:call)
        end
      end

      context "when the inline delivery raises" do
        before do
          create(:kinesis_destination, organization:)
          allow(Sidekiq).to receive(:server?).and_return(true)
          allow(EventDestinations::CustomerUsage::RefreshedService).to receive(:call).and_raise("stream is gone")
          allow(EventDestinations::DeliveryLogger).to receive(:emit)
        end

        it "logs and lets the refresh succeed, because streaming must never fail a wallet refresh" do
          expect(result).to be_success
          expect(customer.reload.awaiting_wallet_refresh).to be(false)
          expect(EventDestinations::DeliveryLogger).to have_received(:emit)
            .with(:failed, hash_including(customer_id: customer.id))
        end

        it "still hands the delivery to the streaming worker" do
          expect { result }.to have_enqueued_job(DeliverEventJob)
            .with("customer_usage.refreshed.v1", customer)
        end
      end

      context "when the destination is inactive" do
        before { create(:kinesis_destination, organization:, active: false) }

        it "enqueues nothing, so switching it off stops the work at the source" do
          expect { result }.not_to have_enqueued_job(DeliverEventJob)
        end
      end

      context "when the destination asks for another event type" do
        before { create(:kinesis_destination, organization:).update_column(:event_types, ["wallet.updated"]) } # rubocop:disable Rails/SkipsModelValidations

        it "enqueues nothing" do
          expect { result }.not_to have_enqueued_job(DeliverEventJob)
        end
      end
    end

    context "when charges have presentation_group_keys" do
      before do
        allow(Invoices::CustomerUsageService).to receive(:call!).and_call_original
        allow(BillableMetrics::AggregationFactory).to receive(:new_instance).and_call_original
      end

      it "calls CustomerUsageService with UsageFilters::WITHOUT_PRESENTATION_FILTER" do
        subject

        customer.active_subscriptions.each do |subscription|
          expect(Invoices::CustomerUsageService).to have_received(:call!).with(hash_including(
            customer:,
            subscription:,
            usage_filters: UsageFilters::WITHOUT_PRESENTATION_FILTER,
            use_usage_buckets: true,
            reuse_tax_rates: true
          ))
        end
      end

      it "calls AggregationFactory with presentation_by as empty array" do
        subject

        expect(BillableMetrics::AggregationFactory).to have_received(:new_instance).at_least(:once) do |args|
          next unless args[:filters].key?(:presentation_by)

          expect(args[:filters][:presentation_by]).to eq([])
        end
      end
    end

    describe "current usage calculation" do
      let(:charges_to_datetime) { 1.week.from_now }
      let(:charges_from_datetime) { 1.week.ago }

      before do
        subscriptions.each do |subscription|
          create(:invoice_subscription, subscription:, charges_from_datetime:, charges_to_datetime:) do |invoice_subscription|
            create(
              :charge_fee,
              # Progressively-billed usage must net against the same metric it bills,
              # so reuse the in-arrears charge that produces the ongoing usage.
              charge: subscription.plan.charges.find { |c| c.billable_metric_id == billable_metric.id },
              subscription:,
              precise_coupons_amount_cents: 0,
              invoice: invoice_subscription.invoice,
              amount_cents: 100,
              taxes_amount_cents: 10
            )

            invoice_subscription.invoice.update!(
              invoice_type: :progressive_billing,
              fees_amount_cents: 110,
              total_amount_cents: 110,
              status: :generating
            )
          end
        end
      end

      context "when generating invoices are included" do
        let(:include_generating_invoices) { true }

        it "returns current usage for customer including generating invoices" do
          expect(result).to be_success

          wallet = result.wallets.first
          expect(wallet.ongoing_usage_balance_cents).to eq 680
          expect(wallet.credits_ongoing_usage_balance).to eq 6.8
          expect(wallet.ongoing_balance_cents).to eq 320
          expect(wallet.credits_ongoing_balance).to eq 3.2
        end
      end

      context "when generating invoices are excluded" do
        let(:include_generating_invoices) { false }

        it "returns current usage for customer excluding generating invoices" do
          expect(result).to be_success

          wallet = result.wallets.first
          expect(wallet.ongoing_usage_balance_cents).to eq 900
          expect(wallet.credits_ongoing_usage_balance).to eq 9.0
          expect(wallet.ongoing_balance_cents).to eq 100
          expect(wallet.credits_ongoing_balance).to eq 1.0
        end
      end
    end

    context "with a 300 cents draft" do
      let(:feature_flags) { %w[product_catalog catalog_wallets] }
      let(:invoice_type) { :contract }
      let(:draft_organization) { create(:organization, feature_flags:) }
      let(:customer) { create(:customer, organization: draft_organization, awaiting_wallet_refresh: true) }

      before do
        contract = create(:contract, organization: draft_organization, customer:)
        draft = create(:invoice, :draft, organization: draft_organization, customer:, invoice_type:, total_amount_cents: 300)
        create(:product_fee, invoice: draft, subscription: nil, contract:,
          contract_rate_card: create(:contract_rate_card, organization: draft_organization, contract:), amount_cents: 300)
      end

      it "leaves a contract draft out of the v1 wallets' ongoing balance, as contract wallets pay it at finalization" do
        expect(result.wallets.sole).to have_attributes(ongoing_usage_balance_cents: 900, ongoing_balance_cents: 1_000 - 900) # usage only
      end

      context "when the draft is not a contract's" do
        let(:invoice_type) { :subscription }

        it "counts it" do
          expect(result.wallets.sole).to have_attributes(ongoing_usage_balance_cents: 900 + 300, ongoing_balance_cents: 1_000 - (900 + 300))
        end
      end

      context "without the catalog_wallets flag" do
        let(:feature_flags) { %w[product_catalog] }

        it "counts the contract draft, as before" do
          expect(result.wallets.sole).to have_attributes(ongoing_usage_balance_cents: 900 + 300, ongoing_balance_cents: 1_000 - (900 + 300))
        end
      end
    end

    context "when failed to calculate current usage" do
      before do
        create(:anrok_customer, customer:)

        allow(Integrations::Aggregator::Taxes::Invoices::CreateDraftService)
          .to receive(:call)
          .and_return(
            Integrations::Aggregator::Taxes::Invoices::CreateDraftService::Result.new.service_failure!(
              code: "customerAddressCouldNotResolve",
              message: "Customer address could not resolve"
            )
          )
      end

      it "fails with an error" do
        expect(result).to be_failure
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:tax_error]).to eq(["customerAddressCouldNotResolve: Customer address could not resolve"])
      end
    end

    context "when the customer has multiple wallets" do
      let!(:first_wallet) do
        create(
          :wallet,
          customer:,
          balance_cents: 1000,
          ongoing_balance_cents: 1000,
          ongoing_usage_balance_cents: 0,
          credits_balance: 10.0,
          credits_ongoing_balance: 10.0,
          credits_ongoing_usage_balance: 0
        )
      end

      let!(:second_wallet) do
        create(
          :wallet,
          customer:,
          balance_cents: 2000,
          ongoing_balance_cents: 2000,
          ongoing_usage_balance_cents: 0,
          credits_balance: 20.0,
          credits_ongoing_balance: 20.0,
          credits_ongoing_usage_balance: 0
        )
      end

      it "refreshes every wallet together" do
        allow(Wallets::Balance::RefreshOngoingUsageService).to receive(:call!).and_call_original

        subject

        expect(Wallets::Balance::RefreshOngoingUsageService)
          .to have_received(:call!).with(hash_including(wallet: first_wallet))
        expect(Wallets::Balance::RefreshOngoingUsageService)
          .to have_received(:call!).with(hash_including(wallet: second_wallet))
      end

      it "updates last_ongoing_balance_sync_at on every wallet" do
        subject

        expect(first_wallet.reload.last_ongoing_balance_sync_at).not_to be_nil
        expect(second_wallet.reload.last_ongoing_balance_sync_at).not_to be_nil
      end

      it "returns all active wallets in the result" do
        expect(result).to be_success
        expect(result.wallets).to match_array(customer.wallets.active)
      end

      context "when a wallet is reserved for its expiration invoices" do
        before do
          first_wallet.update!(expiration_at: 1.hour.ago)
          create(:applied_wallet_expiration, wallet: first_wallet)
        end

        it "allocates no ongoing usage to it" do
          allow(Wallets::Balance::AllocateOngoingUsageByWalletsService).to receive(:call!).and_call_original
          allow(Wallets::Balance::RefreshOngoingUsageService).to receive(:call!).and_call_original

          subject

          expect(Wallets::Balance::AllocateOngoingUsageByWalletsService)
            .to have_received(:call!).with(hash_including(wallets: satisfy { |wallets| wallets.exclude?(first_wallet) }))
          expect(Wallets::Balance::RefreshOngoingUsageService)
            .to have_received(:call!).with(hash_including(wallet: first_wallet, ongoing_usage_amount_cents: 0))
        end
      end
    end

    context "when there are wallet billable metric limitations" do
      subject(:result) { described_class.call(customer: targeted_customer, include_generating_invoices: false) }

      let(:targeted_customer) { create(:customer, organization: targeted_org, awaiting_wallet_refresh: true) }
      let(:targeted_org) { create(:organization) }
      let(:billable_metric1) { create(:billable_metric, organization: targeted_org, aggregation_type: "count_agg") }
      let(:billable_metric2) { create(:billable_metric, organization: targeted_org, aggregation_type: "count_agg") }

      let(:targeted_subscription) { create(:subscription, organization: targeted_org, customer: targeted_customer, started_at: Time.zone.now - 1.year) }

      let(:charge1) do
        create(:standard_charge, plan: targeted_subscription.plan, billable_metric: billable_metric1, properties: {amount: "3"})
      end

      let(:charge2) do
        create(:standard_charge, plan: targeted_subscription.plan, billable_metric: billable_metric2, properties: {amount: "5"})
      end

      let(:targeted_wallet) do
        create(
          :wallet,
          customer: targeted_customer,
          balance_cents: 1000,
          ongoing_balance_cents: 1000,
          ongoing_usage_balance_cents: 0,
          credits_balance: 10.0,
          credits_ongoing_balance: 10.0,
          credits_ongoing_usage_balance: 0,
          priority: 1
        )
      end

      let(:unrestricted_wallet) do
        create(
          :wallet,
          customer: targeted_customer,
          balance_cents: 2000,
          ongoing_balance_cents: 2000,
          ongoing_usage_balance_cents: 0,
          credits_balance: 20.0,
          credits_ongoing_balance: 20.0,
          credits_ongoing_usage_balance: 0,
          priority: 2
        )
      end

      let(:wallet_target) { create(:wallet_target, wallet: targeted_wallet, billable_metric: billable_metric1, organization: targeted_org) }

      before do
        charge1
        charge2
        targeted_wallet
        unrestricted_wallet
        wallet_target

        # 2 events for billable_metric1 -> 2 * $3 = $6 = 600 cents
        create_list(:event, 2, organization: targeted_org, subscription: targeted_subscription, customer: targeted_customer, code: billable_metric1.code)

        # 1 event for billable_metric2 -> 1 * $5 = $5 = 500 cents
        create(:event, organization: targeted_org, subscription: targeted_subscription, customer: targeted_customer, code: billable_metric2.code)
      end

      it "only counts targeted billable metric fees for the targeted wallet" do
        expect(result).to be_success

        # targeted_wallet has wallet_target for billable_metric1 only
        # So it should only count fees for billable_metric1: 600 cents
        expect(targeted_wallet.reload.ongoing_usage_balance_cents).to eq(600)
        expect(targeted_wallet.credits_ongoing_usage_balance).to eq(6.0)
        expect(targeted_wallet.ongoing_balance_cents).to eq(400)
        expect(targeted_wallet.credits_ongoing_balance).to eq(4.0)
      end

      it "counts remaining fees for the unrestricted wallet" do
        expect(result).to be_success

        # unrestricted_wallet should count fees for billable_metric2: 500 cents
        # (billable_metric1 fees are already allocated to targeted_wallet)
        expect(unrestricted_wallet.reload.ongoing_usage_balance_cents).to eq(500)
        expect(unrestricted_wallet.credits_ongoing_usage_balance).to eq(5.0)
        expect(unrestricted_wallet.ongoing_balance_cents).to eq(1500)
        expect(unrestricted_wallet.credits_ongoing_balance).to eq(15.0)
      end
    end

    context "when customer has multi-currency subscriptions" do
      subject(:result) { described_class.call(customer: mc_customer, include_generating_invoices: false) }

      let(:mc_org) { create(:organization) }
      let(:mc_customer) { create(:customer, organization: mc_org, awaiting_wallet_refresh: true) }
      let(:mc_billable_metric) { create(:billable_metric, organization: mc_org, aggregation_type: "count_agg") }
      let(:mc_pia_billable_metric) { create(:billable_metric, organization: mc_org, aggregation_type: "count_agg") }

      let(:usd_plan) { create(:plan, organization: mc_org, amount_cents: 10_000, amount_currency: "USD") }
      let(:eur_plan) { create(:plan, organization: mc_org, amount_cents: 10_000, amount_currency: "EUR") }

      let(:usd_subscription) { create(:subscription, organization: mc_org, customer: mc_customer, plan: usd_plan, started_at: Time.zone.now - 1.year) }
      let(:eur_subscription) { create(:subscription, organization: mc_org, customer: mc_customer, plan: eur_plan, started_at: Time.zone.now - 1.year) }

      let!(:usd_wallet) do
        create(
          :wallet,
          customer: mc_customer,
          organization: mc_org,
          currency: "USD",
          balance_cents: 10_000,
          ongoing_balance_cents: 10_000,
          ongoing_usage_balance_cents: 0,
          credits_balance: 100.0,
          credits_ongoing_balance: 100.0,
          credits_ongoing_usage_balance: 0
        )
      end

      let!(:eur_wallet) do
        create(
          :wallet,
          customer: mc_customer,
          organization: mc_org,
          currency: "EUR",
          balance_cents: 10_000,
          ongoing_balance_cents: 10_000,
          ongoing_usage_balance_cents: 0,
          credits_balance: 100.0,
          credits_ongoing_balance: 100.0,
          credits_ongoing_usage_balance: 0
        )
      end

      before do
        # In-arrears charges
        create(:standard_charge, plan: usd_plan, billable_metric: mc_billable_metric, properties: {amount: "3"})
        create(:standard_charge, plan: eur_plan, billable_metric: mc_billable_metric, properties: {amount: "5"})

        # Pay-in-advance charges
        create(:standard_charge, plan: usd_plan, billable_metric: mc_pia_billable_metric, properties: {amount: "2"}, pay_in_advance: true, invoiceable: true)
        create(:standard_charge, plan: eur_plan, billable_metric: mc_pia_billable_metric, properties: {amount: "4"}, pay_in_advance: true, invoiceable: true)

        # 2 events for USD in-arrears -> 2 * $3 = 600 cents
        create_list(
          :event, 2,
          organization: mc_org,
          subscription: usd_subscription,
          customer: mc_customer,
          code: mc_billable_metric.code
        )

        # 3 events for EUR in-arrears -> 3 * €5 = 1500 cents
        create_list(
          :event, 3,
          organization: mc_org,
          subscription: eur_subscription,
          customer: mc_customer,
          code: mc_billable_metric.code
        )

        # 1 event for USD PIA -> 1 * $2 = 200 cents (included in total usage, subtracted as billed)
        create(
          :event,
          organization: mc_org,
          subscription: usd_subscription,
          customer: mc_customer,
          code: mc_pia_billable_metric.code
        )

        # 1 event for EUR PIA -> 1 * €4 = 400 cents (included in total usage, subtracted as billed)
        create(
          :event,
          organization: mc_org,
          subscription: eur_subscription,
          customer: mc_customer,
          code: mc_pia_billable_metric.code
        )
      end

      it "calculates ongoing balance separately per currency" do
        expect(result).to be_success

        # USD: in-arrears 600 + PIA 200 = 800 total usage, minus 200 PIA billed = 600 ongoing usage
        expect(usd_wallet.reload.ongoing_usage_balance_cents).to eq(600)
        expect(usd_wallet.ongoing_balance_cents).to eq(9400)

        # EUR: in-arrears 1500 + PIA 400 = 1900 total usage, minus 400 PIA billed = 1500 ongoing usage
        expect(eur_wallet.reload.ongoing_usage_balance_cents).to eq(1500)
        expect(eur_wallet.ongoing_balance_cents).to eq(8500)
      end
    end

    context "when ongoing usage cascades across multiple wallets" do
      subject(:result) { described_class.call(customer: cascade_customer, include_generating_invoices: false) }

      let(:cascade_org) { create(:organization) }
      let(:cascade_customer) { create(:customer, organization: cascade_org, awaiting_wallet_refresh: true) }
      let(:cascade_bm) { create(:billable_metric, organization: cascade_org, aggregation_type: "count_agg") }
      let(:cascade_subscription) { create(:subscription, organization: cascade_org, customer: cascade_customer, started_at: Time.zone.now - 1.year) }

      # Wallet B (free, consumed first) and Wallet A (paid), as in the ticket worked example.
      let(:wallet_b) do
        create(:wallet, customer: cascade_customer, organization: cascade_org, balance_cents: 50, priority: 1,
          ongoing_balance_cents: 50, credits_balance: 0.5, credits_ongoing_balance: 0.5)
      end
      let(:wallet_a) do
        create(:wallet, customer: cascade_customer, organization: cascade_org, balance_cents: 150, priority: 2,
          ongoing_balance_cents: 150, credits_balance: 1.5, credits_ongoing_balance: 1.5)
      end

      before do
        create(:standard_charge, plan: cascade_subscription.plan, billable_metric: cascade_bm, properties: {amount: "0.8"})
        wallet_b
        wallet_a
        # 1 event * $0.80 = 80 cents of ongoing usage
        create(:event, organization: cascade_org, subscription: cascade_subscription, customer: cascade_customer, code: cascade_bm.code)
      end

      it "fills the priority wallet then spills the overflow onto the next" do
        expect(result).to be_success

        expect(wallet_b.reload.ongoing_balance_cents).to eq(0)
        expect(wallet_b.ongoing_usage_balance_cents).to eq(50)
        expect(wallet_a.reload.ongoing_balance_cents).to eq(120)
        expect(wallet_a.ongoing_usage_balance_cents).to eq(30)
      end

      context "when the priority wallet has an active threshold-based recurring rule" do
        before { create(:recurring_transaction_rule, wallet: wallet_b, organization: cascade_org, trigger: :threshold) }

        it "keeps the legacy behavior: the threshold wallet goes negative and does not cascade" do
          expect(result).to be_success

          expect(wallet_b.reload.ongoing_balance_cents).to eq(-30)
          expect(wallet_b.ongoing_usage_balance_cents).to eq(80)
          expect(wallet_a.reload.ongoing_balance_cents).to eq(150)
          expect(wallet_a.ongoing_usage_balance_cents).to eq(0)
        end
      end
    end
  end

  describe "reservation counter", cache: :redis do
    subject(:result) { described_class.call(customer:) }

    let(:customer) { create(:customer) }
    let(:wallet) { create(:wallet, customer:, x402_enabled: true) }
    let(:key) { "x402:reserved:#{wallet.id}" }
    let(:claim_key) { "x402:refreshing:#{customer.id}" }

    before do
      wallet
      allow(X402::RefreshClaim).to receive(:acquire).and_call_original
    end

    context "with a reservation" do
      before { Rails.cache.redis.then { it.set(key, 30, ex: 3600) } }

      it "releases the captured amount" do
        result

        expect(Rails.cache.read(key, raw: true)).to eq("0")
      end

      it "drops the claim after the refresh" do
        result

        expect(Rails.cache.redis.then { it.exists?(claim_key) }).to be(false)
      end

      context "when another refresh holds the claim" do
        before { Rails.cache.redis.then { it.set(claim_key, "other", ex: 300) } }

        it "leaves the counter untouched" do
          result

          expect(Rails.cache.read(key, raw: true)).to eq("30")
        end

        it "leaves the claim untouched" do
          result

          expect(Rails.cache.redis.then { it.get(claim_key) }).to eq("other")
        end
      end

      context "with an overlapping refresh" do
        before do
          overlapped = false

          allow(Wallets::Balance::AllocateOngoingUsageByWalletsService).to receive(:call!).and_wrap_original do |original, **args|
            unless overlapped
              overlapped = true
              described_class.call(customer:)
            end

            original.call(**args)
          end
        end

        it "releases the captured amount once" do
          result

          expect(Rails.cache.read(key, raw: true)).to eq("0")
        end
      end

      context "with a reservation made during the refresh" do
        before do
          allow(Wallets::Balance::AllocateOngoingUsageByWalletsService).to receive(:call!).and_wrap_original do |original, **args|
            Rails.cache.redis.then { it.incrby(key, 7) }
            original.call(**args)
          end
        end

        it "keeps the reservation made after the capture" do
          result

          expect(Rails.cache.read(key, raw: true)).to eq("7")
        end
      end

      context "with the wallet of an agent storefront" do
        let(:wallet) { create(:wallet, customer:, code: Agents::Registration::WALLET_CODE, x402_enabled: false) }

        it "releases the captured amount" do
          result

          expect(Rails.cache.read(key, raw: true)).to eq("0")
        end
      end

      context "with a wallet not enabled for x402" do
        let(:wallet) { create(:wallet, customer:, x402_enabled: false) }

        it "leaves the key untouched" do
          result

          expect(Rails.cache.read(key, raw: true)).to eq("30")
        end

        it "takes no claim" do
          result

          expect(X402::RefreshClaim).not_to have_received(:acquire)
        end
      end

      context "when the counter is switched off" do
        let(:customer) { create(:customer, organization: create(:organization, feature_flags: ["x402_reservation_counter_disabled"])) }

        it "leaves the key untouched" do
          result

          expect(Rails.cache.read(key, raw: true)).to eq("30")
        end

        it "takes no claim" do
          result

          expect(X402::RefreshClaim).not_to have_received(:acquire)
        end
      end

      context "when the wrapping transaction rolls back" do
        it "leaves the key untouched" do
          ActiveRecord::Base.transaction do
            described_class.call(customer:)
            raise ActiveRecord::Rollback
          end

          expect(Rails.cache.read(key, raw: true)).to eq("30")
        end

        it "drops the claim" do
          ActiveRecord::Base.transaction do
            described_class.call(customer:)
            raise ActiveRecord::Rollback
          end

          expect(Rails.cache.redis.then { it.exists?(claim_key) }).to be(false)
        end
      end

      context "when a wrapping transaction commits" do
        subject(:key_inside_transaction) do
          ActiveRecord::Base.transaction do
            described_class.call(customer:)
            Rails.cache.read(key, raw: true)
          end
        end

        it "defers the release until the commit" do
          expect(key_inside_transaction).to eq("30")
        end

        it "releases the captured amount after the commit" do
          key_inside_transaction

          expect(Rails.cache.read(key, raw: true)).to eq("0")
        end

        it "holds the claim until the commit" do
          ActiveRecord::Base.transaction do
            described_class.call(customer:)

            expect(Rails.cache.redis.then { it.exists?(claim_key) }).to be(true)
          end
        end

        it "drops the claim after the commit" do
          key_inside_transaction

          expect(Rails.cache.redis.then { it.exists?(claim_key) }).to be(false)
        end
      end

      context "when the refresh fails" do
        let(:failed_result) { BaseResult.new }
        let(:failure) { BaseService::ServiceFailure.new(failed_result, code: "failed", error_message: "failed") }

        before do
          allow(Wallets::Balance::RefreshOngoingUsageService).to receive(:call!).and_raise(failure)
        end

        it "returns the failed result" do
          expect(result).to eq(failed_result)
        end

        it "leaves the key untouched" do
          result

          expect(Rails.cache.read(key, raw: true)).to eq("30")
        end

        it "drops the claim" do
          result

          expect(Rails.cache.redis.then { it.exists?(claim_key) }).to be(false)
        end
      end

      context "when the refresh raises an unexpected error" do
        before do
          allow(Wallets::Balance::RefreshOngoingUsageService).to receive(:call!).and_raise(StandardError)
        end

        it "raises the error" do
          expect { result }.to raise_error(StandardError)
        end

        it "leaves the counter untouched" do
          begin
            result
          rescue
            nil
          end

          expect(Rails.cache.read(key, raw: true)).to eq("30")
        end

        it "drops the claim" do
          begin
            result
          rescue
            nil
          end

          expect(Rails.cache.redis.then { it.exists?(claim_key) }).to be(false)
        end
      end

      context "when the refresh fails inside a committing transaction" do
        subject(:result_in_transaction) do
          ActiveRecord::Base.transaction { described_class.call(customer:) }
        end

        let(:failed_result) { BaseResult.new }
        let(:failure) { BaseService::ServiceFailure.new(failed_result, code: "failed", error_message: "failed") }

        before do
          allow(Wallets::Balance::RefreshOngoingUsageService).to receive(:call!).and_raise(failure)
        end

        it "leaves the counter untouched" do
          result_in_transaction

          expect(Rails.cache.read(key, raw: true)).to eq("30")
        end

        it "drops the claim" do
          result_in_transaction

          expect(Rails.cache.redis.then { it.exists?(claim_key) }).to be(false)
        end
      end
    end

    context "with a negative reservation" do
      before { Rails.cache.redis.then { it.set(key, -5, ex: 3600) } }

      it "releases it" do
        result

        expect(Rails.cache.read(key, raw: true)).to eq("0")
      end
    end

    context "without reservations" do
      it "does not create the key" do
        result

        expect(Rails.cache.redis.then { it.exists?(key) }).to be(false)
      end
    end
  end
end
