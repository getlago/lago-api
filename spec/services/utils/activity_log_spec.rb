# frozen_string_literal: true

RSpec.describe Utils::ActivityLog, :capture_kafka_messages do
  subject(:activity_log) { described_class }

  let(:api_key) { create(:api_key) }
  let(:coupon) { create(:coupon, organization:) }
  let(:serialized_coupon) do
    {
      topic: "activity_logs",
      key: "#{organization.id}--activity-id",
      payload: payload.to_json
    }
  end
  let(:activity_type) { "coupon.created" }
  let(:activity_object_changes) { {} }
  let(:payload) do
    {
      activity_source: "api",
      api_key_id: api_key.id,
      user_id: nil,
      activity_type:,
      activity_id: "activity-id",
      logged_at: Time.current.iso8601[...-1],
      created_at: Time.current.iso8601[...-1],
      resource_id: coupon.id,
      resource_type: "Coupon",
      organization_id: organization.id,
      activity_object: V1::CouponSerializer.new(coupon).serialize,
      activity_object_changes:,
      external_customer_id: nil,
      external_subscription_id: nil
    }
  end

  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:membership, refind: true) { create(:membership) }

  before_all do
    create_default(:customer)
  end

  before do
    allow(CurrentContext).to receive(:membership).and_return(membership.id)
    allow(CurrentContext).to receive(:api_key_id).and_return(api_key.id)
    allow(CurrentContext).to receive(:source).and_return("api")
    travel_to(Time.zone.parse("2023-03-22 12:00:00"))
  end

  around do |example|
    if example.metadata[:kafka_configured]
      ENV["LAGO_KAFKA_BOOTSTRAP_SERVERS"] = "kafka"
      ENV["LAGO_KAFKA_ACTIVITY_LOGS_TOPIC"] = "activity_logs"
    end
    example.run
  ensure
    ENV["LAGO_KAFKA_BOOTSTRAP_SERVERS"] = nil
    ENV["LAGO_KAFKA_ACTIVITY_LOGS_TOPIC"] = nil
  end

  describe ".produce_after_commit" do
    def test_produce_after_commit(&block)
      produce_result = ApplicationRecord.transaction do
        produce_result = activity_log.produce_after_commit(coupon, activity_type, activity_id: "activity-id", &block)

        expect(karafka_producer).not_to have_received(:produce_async)
        produce_result
      end

      expect(karafka_producer).to have_received(:produce_async).with(
        **serialized_coupon
      )

      produce_result
    end

    context "when kafka is configured", :kafka_configured do
      let(:result) { Coupons::UpdateService::Result.new }

      context "when providing a block" do
        let(:activity_type) { "coupon.updated" }
        let!(:coupon_name_before_update) { coupon.name }
        let(:activity_object_changes) { {"name" => [coupon_name_before_update, "new name"]} }

        it "produces the event on kafka after the commit" do
          produce_result = test_produce_after_commit {
            coupon.update!(name: "new name")
            result.coupon = coupon
            result
          }

          expect(produce_result).to eq(result)
        end
      end

      context "when not providing a block" do
        it "prouce the event after the commit" do
          produce_result = test_produce_after_commit

          expect(produce_result).to be_nil
        end
      end
    end
  end

  describe ".produce" do
    context "when kafka is configured", :kafka_configured do
      it "produces the event on kafka" do
        activity_log.produce(coupon, "coupon.created", activity_id: "activity-id") { BaseService::Result.new }

        expect(karafka_producer).to have_received(:produce_async).with(
          **serialized_coupon
        )
      end

      context "when the object is a wallet transaction" do
        let(:wallet) { create(:wallet, organization:) }
        let(:wallet_transaction) { create(:wallet_transaction, wallet:, organization:) }

        it "uses wallet as resource" do
          activity_log.produce(wallet_transaction, "wallet_transaction.created", activity_id: "activity-id") { BaseService::Result.new }

          expect(karafka_producer).to have_received(:produce_async).with(
            topic: "activity_logs",
            key: "#{organization.id}--activity-id",
            payload: {
              activity_source: "api",
              api_key_id: api_key.id,
              user_id: nil,
              activity_type: "wallet_transaction.created",
              activity_id: "activity-id",
              logged_at: Time.current.iso8601[...-1],
              created_at: Time.current.iso8601[...-1],
              resource_id: wallet.id,
              resource_type: "Wallet",
              organization_id: organization.id,
              activity_object: V1::WalletTransactionSerializer.new(wallet_transaction).serialize,
              activity_object_changes: {},
              external_customer_id: wallet.customer.external_id,
              external_subscription_id: nil
            }.to_json
          )
        end
      end

      context "when the object is a quote version" do
        let(:quote) { create(:quote, organization:) }
        let(:quote_version) { create(:quote_version, quote:, organization:) }

        it "uses quote as resource" do
          activity_log.produce(quote_version, "quote.approved", activity_id: "activity-id") { BaseService::Result.new }

          expect(karafka_producer).to have_received(:produce_async).with(
            topic: "activity_logs",
            key: "#{organization.id}--activity-id",
            payload: {
              activity_source: "api",
              api_key_id: api_key.id,
              user_id: nil,
              activity_type: "quote.approved",
              activity_id: "activity-id",
              logged_at: Time.current.iso8601[...-1],
              created_at: Time.current.iso8601[...-1],
              resource_id: quote.id,
              resource_type: "Quote",
              organization_id: organization.id,
              activity_object: V1::QuoteVersionSerializer.new(quote_version, includes: %i[billing_items]).serialize,
              activity_object_changes: {},
              external_customer_id: quote.customer.external_id,
              external_subscription_id: nil
            }.to_json
          )
        end
      end

      context "when the object is a payment receipt" do
        let(:payment_receipt) { create(:payment_receipt, organization:) }

        it "uses payment receipt as resource" do
          activity_log.produce(payment_receipt, "payment_receipt.created", activity_id: "activity-id") { BaseService::Result.new }

          expect(karafka_producer).to have_received(:produce_async) do |args|
            payload = JSON.parse(args[:payload])
            expect(payload).to include("resource_type" => "PaymentReceipt", "resource_id" => payment_receipt.id)
          end
        end
      end

      context "with catalog applied cards and rates" do
        let(:rate_card_rate) { create(:rate_card_rate, organization:) }
        let(:plan_rate_card) { create(:plan_rate_card, organization:) }
        let(:contract_rate_card) { create(:contract_rate_card, organization:) }
        let(:plan_wallet) { create(:plan_wallet, organization:) }
        let(:contract_wallet) do
          create(:catalog_wallet, organization:, balance_cents: 43_000, ongoing_balance_cents: 41_500, last_ongoing_balance_sync_at: Time.current)
        end

        it "serializes a rate without assuming a customer association" do
          activity_log.produce(rate_card_rate, "rate_card_rate.created")

          expect(karafka_producer).to have_received(:produce_async) do |args|
            payload = JSON.parse(args[:payload])
            expect(payload).to include("resource_type" => "RateCardRate", "external_customer_id" => nil)
            expect(payload.fetch("activity_object")).to include("rate_card_code" => rate_card_rate.rate_card.code)
          end
        end

        it "keeps the parent code in the delayed activity payload after both records are discarded" do
          rate_card = rate_card_rate.rate_card
          other_rate_card = create(:rate_card, organization:, code: "other-card")

          rate_card_rate.discard
          rate_card.discard
          delayed_rate = RateCardRate.with_discarded.find(rate_card_rate.id)

          activity_log.produce(delayed_rate, "rate_card_rate.deleted")

          expect(karafka_producer).to have_received(:produce_async) do |args|
            payload = JSON.parse(args[:payload])
            expect(payload.fetch("activity_object")).to include("rate_card_code" => rate_card.code)
            expect(payload.fetch("activity_object")).not_to include("rate_card_code" => other_rate_card.code)
          end
        end

        it "uses the applied plan card serializer without a customer association" do
          activity_log.produce(plan_rate_card, "plan_rate_card.created")

          expect(karafka_producer).to have_received(:produce_async) do |args|
            payload = JSON.parse(args[:payload])
            expect(payload).to include("resource_type" => "PlanRateCard", "external_customer_id" => nil)
            expect(payload.fetch("activity_object")).to include("lago_id" => plan_rate_card.id)
          end
        end

        it "serializes a plan wallet template with its taxes, metadata and credit allocations, without a customer association" do
          activity_log.produce(plan_wallet, "plan_wallet.created")

          expect(karafka_producer).to have_received(:produce_async) do |args|
            payload = JSON.parse(args[:payload])
            expect(payload).to include("resource_type" => "PlanWallet", "external_customer_id" => nil)
            expect(payload.fetch("activity_object")).to include("lago_id" => plan_wallet.id, "scope" => [], "taxes" => [], "metadata" => nil, "credit_allocations" => [])
          end
        end

        it "files a plan entitlement under its catalog plan, with the entitlement render and the changes it is given" do
          entitlement = create(:entitlement, :catalog_plan, organization:, catalog_plan: create(:catalog_plan, organization:, code: "premium"))
          changes = {"values" => [nil, [{privilege_code: "max", value: 10}]]}

          activity_log.produce(entitlement, "plan_entitlement.created", changes:)

          expect(karafka_producer).to have_received(:produce_async) do |args|
            payload = JSON.parse(args[:payload])
            expect(payload).to include("resource_type" => "CatalogPlan", "resource_id" => entitlement.catalog_plan_id, "external_customer_id" => nil)
            expect(payload.fetch("activity_object")).to eq(JSON.parse(V2::PlanEntitlementSerializer.new(entitlement).serialize.to_json))
            expect(payload.fetch("activity_object_changes")).to eq("values" => [nil, [{"privilege_code" => "max", "value" => 10}]])
          end
        end

        it "logs the activity object it is given in place of the serialized object" do
          entitlement = create(:entitlement, :catalog_plan, organization:, catalog_plan: create(:catalog_plan, organization:, code: "premium"))
          activity_object = {lago_id: entitlement.id, values: [{privilege_code: "max", value: 10}]}

          activity_log.produce(entitlement, "plan_entitlement.deleted", activity_object:)

          expect(karafka_producer).to have_received(:produce_async) do |args|
            payload = JSON.parse(args[:payload])
            expect(payload.fetch("activity_object")).to eq("lago_id" => entitlement.id, "values" => [{"privilege_code" => "max", "value" => 10}])
          end
        end

        it "uses the applied contract card serializer and its customer" do
          activity_log.produce(contract_rate_card, "contract_rate_card.created")

          expect(karafka_producer).to have_received(:produce_async) do |args|
            payload = JSON.parse(args[:payload])
            expect(payload).to include("resource_type" => "ContractRateCard", "external_customer_id" => contract_rate_card.contract.customer.external_id)
            expect(payload.fetch("activity_object")).to include("lago_id" => contract_rate_card.id)
          end
        end

        it "serializes a contract wallet with its taxes, metadata and credit allocations, and its customer" do
          activity_log.produce(contract_wallet, "contract_wallet.created")

          expect(karafka_producer).to have_received(:produce_async) do |args|
            payload = JSON.parse(args[:payload])
            expect(payload).to include("resource_type" => "CatalogWallet", "external_customer_id" => contract_wallet.customer.external_id)
            expect(payload.fetch("activity_object")).to include(
              "lago_id" => contract_wallet.id,
              "balance_cents" => 43_000,
              "ongoing_balance_cents" => 41_500,
              "credits_balance" => "430.00",
              "credits_ongoing_balance" => "415.00",
              "scope" => [],
              "taxes" => [],
              "metadata" => nil,
              "credit_allocations" => []
            )
          end
        end

        context "with a contract credit allocation" do
          let(:credit_allocation) { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet) }
          let(:activity_type) { "contract_wallet_credit_allocation.created" }
          let(:activity_object) { {"credit_amount" => "100.00", "granted_billing_cycles" => 0, "deleted_at" => nil} }

          shared_examples "a credit allocation filed under its wallet customer" do
            it "serializes it with its wallet customer" do
              activity_log.produce(credit_allocation, activity_type)

              expect(karafka_producer).to have_received(:produce_async) do |args|
                payload = JSON.parse(args[:payload])
                expect(payload).to include(
                  "activity_type" => activity_type,
                  "resource_type" => "CatalogWalletCreditAllocation",
                  "resource_id" => credit_allocation.id,
                  "external_customer_id" => contract_wallet.customer.external_id
                )
                expect(payload.fetch("activity_object")).to include("lago_id" => credit_allocation.id, **activity_object)
              end
            end
          end

          it_behaves_like "a credit allocation filed under its wallet customer"

          context "when its wallet is logged" do
            before do
              credit_allocation
              create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, code: "removed", deleted_at: Time.current)
            end

            it "lists the kept credit allocations in the wallet" do
              activity_log.produce(contract_wallet, "contract_wallet.created")

              expect(karafka_producer).to have_received(:produce_async) do |args|
                credit_allocations = JSON.parse(args[:payload]).fetch("activity_object").fetch("credit_allocations")
                expect(credit_allocations.map { it["lago_id"] }).to eq([credit_allocation.id])
              end
            end
          end

          context "when the credit allocation is deleted" do
            let(:credit_allocation) do
              create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, deleted_at: Time.current)
            end
            let(:activity_type) { "contract_wallet_credit_allocation.deleted" }
            let(:activity_object) { {"deleted_at" => be_present} }

            it_behaves_like "a credit allocation filed under its wallet customer"
          end
        end

        context "with a plan credit allocation" do
          let(:credit_allocation) { create(:plan_wallet_credit_allocation, organization:, plan_wallet:) }
          let(:activity_type) { "plan_wallet_credit_allocation.created" }
          let(:activity_object) { {"credit_amount" => "100.00", "deleted_at" => nil} }

          shared_examples "a credit allocation filed without a customer" do
            it "serializes it in the plan shape, without a customer" do
              activity_log.produce(credit_allocation, activity_type)

              expect(karafka_producer).to have_received(:produce_async) do |args|
                payload = JSON.parse(args[:payload])
                expect(payload).to include(
                  "activity_type" => activity_type,
                  "resource_type" => "PlanWalletCreditAllocation",
                  "resource_id" => credit_allocation.id,
                  "external_customer_id" => nil
                )
                expect(payload.fetch("activity_object")).to include(
                  "lago_id" => credit_allocation.id,
                  "lago_wallet_id" => plan_wallet.id,
                  "plan_code" => plan_wallet.catalog_plan.code,
                  **activity_object
                )
                expect(payload.fetch("activity_object")).not_to have_key("granted_billing_cycles")
              end
            end
          end

          it_behaves_like "a credit allocation filed without a customer"

          context "when its plan wallet is logged" do
            before do
              credit_allocation
              create(:plan_wallet_credit_allocation, organization:, plan_wallet:, code: "removed", deleted_at: Time.current)
            end

            it "lists the kept credit allocations in the plan wallet" do
              activity_log.produce(plan_wallet, "plan_wallet.created")

              expect(karafka_producer).to have_received(:produce_async) do |args|
                credit_allocations = JSON.parse(args[:payload]).fetch("activity_object").fetch("credit_allocations")
                expect(credit_allocations.map { it["lago_id"] }).to eq([credit_allocation.id])
              end
            end
          end

          context "when the credit allocation is deleted" do
            let(:credit_allocation) do
              create(:plan_wallet_credit_allocation, organization:, plan_wallet:, deleted_at: Time.current)
            end
            let(:activity_type) { "plan_wallet_credit_allocation.deleted" }
            let(:activity_object) { {"deleted_at" => be_present} }

            it_behaves_like "a credit allocation filed without a customer"
          end
        end
      end

      # The charge-level endpoints log plan.updated around a fixed charge write: the diff must show it.
      context "when a fixed charge of a plan is updated" do
        let(:plan) { create(:plan, organization:) }
        let(:fixed_charge) { create(:fixed_charge, plan:, units: 1) }
        let(:produced_payload) { JSON.parse(kafka_messages.sole[:payload]) }

        before { fixed_charge }

        it "logs the fixed charges of the plan before and after the write" do
          activity_log.produce(plan, "plan.updated") do
            fixed_charge.update!(units: 5)
            BaseService::Result.new
          end

          expect(produced_payload.fetch("activity_object").fetch("fixed_charges").map { it.slice("lago_id", "units") })
            .to eq([{"lago_id" => fixed_charge.id, "units" => "5.0"}])
          expect(produced_payload.fetch("activity_object_changes").transform_values { |change| change.map { |list| list.map { it.slice("lago_id", "units") } } })
            .to eq("fixed_charges" => [[{"lago_id" => fixed_charge.id, "units" => "1.0"}], [{"lago_id" => fixed_charge.id, "units" => "5.0"}]])
        end
      end

      # The v2 REST endpoints render catalog records and contracts through the same serializers, so
      # a key that a REST change adds, drops or renames fails here.
      context "when the object is a v2 record" do
        subject(:produce) { activity_log.produce(record, activity_type) { BaseService::Result.new } }

        let(:produced_payload) { JSON.parse(kafka_messages.sole[:payload], symbolize_names: true) }
        let(:timestamp) { "2023-03-22T12:00:00Z" }
        let(:product_category) do
          create(
            :product_category,
            organization:,
            name: "Compute",
            code: "compute",
            description: "Compute products",
            invoice_display_name: "Compute usage"
          )
        end
        let(:product) do
          create(
            :product,
            organization:,
            product_category:,
            billable_metric:,
            name: "API",
            code: "api",
            description: "API product",
            invoice_display_name: "API calls"
          )
        end
        let(:product_filter) do
          create(
            :product_filter,
            organization:,
            product:,
            name: "US",
            code: "us",
            description: "US traffic",
            invoice_display_name: "US calls"
          )
        end
        let(:vat) { create(:tax, organization:, name: "VAT", code: "vat", rate: 20.0, description: "French VAT") }
        let(:gst) { create(:tax, organization:, name: "GST", code: "gst", rate: 5.0, description: "Canadian GST") }
        # The V2 shape of the taxes: without applied_to_organization nor counts, with deleted_at.
        let(:vat_v2_payload) do
          {
            lago_id: vat.id,
            name: "VAT",
            code: "vat",
            rate: 20.0,
            description: "French VAT",
            created_at: timestamp,
            updated_at: timestamp,
            deleted_at: nil
          }
        end
        let(:gst_v2_payload) do
          {
            lago_id: gst.id,
            name: "GST",
            code: "gst",
            rate: 5.0,
            description: "Canadian GST",
            created_at: timestamp,
            updated_at: timestamp,
            deleted_at: nil
          }
        end

        let_it_be(:billable_metric) { create(:billable_metric, organization:, code: "api_calls") }

        context "with a catalog plan" do
          let(:record) { catalog_plan }
          let(:activity_type) { "plan.created" }
          let(:catalog_plan) do
            create(
              :catalog_plan,
              organization:,
              name: "Premium",
              invoice_display_name: "Premium plan",
              code: "premium",
              description: "Premium description",
              currency: "EUR"
            )
          end
          let(:stored_metadata) { {"crm_id" => "123"} }

          before do
            create(:plan_rate_card, organization:, catalog_plan:)

            create(:plan_applied_tax, :catalog_plan, organization:, catalog_plan:, tax: vat)
            create(:plan_applied_tax, :catalog_plan, organization:, catalog_plan:, tax: create(:tax, organization:, deleted_at: Time.current))
            create(:item_metadata, owner: catalog_plan, organization:, value: stored_metadata) if stored_metadata
          end

          it "serializes the plan with its kept taxes, without the count of its rate cards" do
            produce

            expect(produced_payload[:activity_object]).to eq(
              lago_id: catalog_plan.id,
              name: "Premium",
              invoice_display_name: "Premium plan",
              code: "premium",
              description: "Premium description",
              currency: "EUR",
              created_at: timestamp,
              deleted_at: nil,
              taxes: [vat_v2_payload],
              metadata: {crm_id: "123"}
            )
          end

          context "without metadata" do
            let(:stored_metadata) { nil }

            it "serializes the metadata as null" do
              produce

              expect(produced_payload[:activity_object]).to include(metadata: nil)
            end
          end

          # The plan.deleted webhook keeps the count of its rate cards, its log does not.
          context "when the plan is deleted" do
            let(:activity_type) { "plan.deleted" }

            before { catalog_plan.discard! }

            it "serializes the plan with its deletion date, without the count of its rate cards" do
              produce

              expect(produced_payload[:activity_object]).to eq(
                lago_id: catalog_plan.id,
                name: "Premium",
                invoice_display_name: "Premium plan",
                code: "premium",
                description: "Premium description",
                currency: "EUR",
                created_at: timestamp,
                deleted_at: timestamp,
                taxes: [vat_v2_payload],
                metadata: {crm_id: "123"}
              )
            end
          end
        end

        context "with a product" do
          let(:record) { product }
          let(:activity_type) { "product.created" }

          before { create(:product_filter, organization:, product:) }

          it "serializes the product, without the count of its filters" do
            produce

            expect(produced_payload[:activity_object]).to eq(
              lago_id: product.id,
              product_category_code: "compute",
              billable_metric_code: "api_calls",
              name: "API",
              code: "api",
              description: "API product",
              invoice_display_name: "API calls",
              product_type: "metered",
              created_at: timestamp,
              updated_at: timestamp,
              deleted_at: nil
            )
          end
        end

        context "with a deleted product" do
          let(:record) { product }
          let(:activity_type) { "product.deleted" }

          before { product.discard! }

          it "serializes the product with its deletion date" do
            produce

            expect(produced_payload[:activity_object]).to eq(
              lago_id: product.id,
              product_category_code: "compute",
              billable_metric_code: "api_calls",
              name: "API",
              code: "api",
              description: "API product",
              invoice_display_name: "API calls",
              product_type: "metered",
              created_at: timestamp,
              updated_at: timestamp,
              deleted_at: timestamp
            )
          end
        end

        context "with a product category" do
          let(:record) { product_category }
          let(:activity_type) { "product_category.created" }

          before { create(:product, organization:, product_category:) }

          it "serializes the category, without the count of its products" do
            produce

            expect(produced_payload[:activity_object]).to eq(
              lago_id: product_category.id,
              name: "Compute",
              code: "compute",
              description: "Compute products",
              invoice_display_name: "Compute usage",
              created_at: timestamp,
              updated_at: timestamp,
              deleted_at: nil
            )
          end
        end

        context "with a product filter" do
          let(:record) { product_filter }
          let(:activity_type) { "product_filter.created" }
          let(:region) { create(:billable_metric_filter, billable_metric:, key: "region", values: %w[us eu]) }
          let(:cloud) { create(:billable_metric_filter, billable_metric:, key: "cloud", values: %w[aws gcp]) }

          before do
            # Values are listed by creation time.
            create(:product_filter_value, organization:, product_filter:, billable_metric_filter: region, value: "us", created_at: 2.minutes.ago)
            create(:product_filter_value, organization:, product_filter:, billable_metric_filter: cloud, value: nil, created_at: 1.minute.ago)
            create(:product_filter_value, organization:, product_filter:, billable_metric_filter: region, value: "eu", deleted_at: Time.current)
          end

          it "serializes the filter with its kept values" do
            produce

            expect(produced_payload[:activity_object]).to eq(
              lago_id: product_filter.id,
              product_code: "api",
              product_category_code: "compute",
              name: "US",
              code: "us",
              description: "US traffic",
              invoice_display_name: "US calls",
              values: [
                {key: "region", value: "us"},
                {key: "cloud", value: nil}
              ],
              created_at: timestamp,
              updated_at: timestamp,
              deleted_at: nil
            )
          end
        end

        context "with a rate card" do
          let(:record) { rate_card }
          let(:activity_type) { "rate_card.created" }
          let(:rate_card) do
            create(
              :rate_card,
              organization:,
              product:,
              product_filter:,
              name: "US API calls",
              code: "api_us",
              description: "API calls from the US",
              currency: "EUR"
            )
          end
          let(:terminated_rate) { create(:rate_card_rate, organization:, rate_card:, code: "launch", effective_from: Time.zone.parse("2023-01-01")) }
          let(:active_rate) { create(:rate_card_rate, organization:, rate_card:, code: "current", effective_from: Time.zone.parse("2023-02-01")) }
          let(:pending_rate) { create(:rate_card_rate, organization:, rate_card:, code: "next", effective_from: Time.zone.parse("2023-04-01")) }
          # As /rates lists them, the latest effective_from first.
          let(:rate_payloads) do
            [
              rate_payload(pending_rate, code: "next", effective_from: "2023-04-01T00:00:00Z", status: "pending"),
              rate_payload(active_rate, code: "current", effective_from: "2023-02-01T00:00:00Z", status: "active"),
              rate_payload(terminated_rate, code: "launch", effective_from: "2023-01-01T00:00:00Z", status: "terminated")
            ]
          end

          before do
            # Created in effective_from order, because a rate can only be appended after the active one.
            terminated_rate
            active_rate
            pending_rate
            # Discarded where it would otherwise be the active rate.
            create(:rate_card_rate, organization:, rate_card:, code: "dropped", effective_from: Time.zone.parse("2023-03-01"), deleted_at: Time.current)

            # Linked oldest first: listed by their links, the latest first.
            create(:rate_card_applied_tax, organization:, rate_card:, tax: gst, created_at: 2.minutes.ago)
            create(:rate_card_applied_tax, organization:, rate_card:, tax: vat, created_at: 1.minute.ago)
            create(:rate_card_applied_tax, organization:, rate_card:, tax: create(:tax, organization:, deleted_at: Time.current))
          end

          def rate_payload(rate, code:, effective_from:, status:)
            {
              lago_id: rate.id,
              code:,
              rate_card_code: "api_us",
              effective_from:,
              status:,
              rate_model: "standard",
              rate_properties: {amount: "10"},
              min_amount_cents: 0,
              billing_interval_count: 1,
              billing_interval_unit: "month",
              applied_pricing_unit_conversion_rate: nil,
              created_at: timestamp,
              updated_at: timestamp,
              deleted_at: nil
            }
          end

          it "serializes the card with its kept rates and its kept taxes" do
            produce

            expect(produced_payload[:activity_object]).to eq(
              lago_id: rate_card.id,
              product_code: "api",
              product_filter_code: "us",
              name: "US API calls",
              code: "api_us",
              description: "API calls from the US",
              currency: "EUR",
              billing_timing: "arrears",
              proration: false,
              display_on_invoice: true,
              regroup_paid_fees: nil,
              applied_pricing_unit_code: nil,
              created_at: timestamp,
              updated_at: timestamp,
              deleted_at: nil,
              taxes: [vat_v2_payload, gst_v2_payload],
              rates: rate_payloads
            )
          end

          context "when a rate is added" do
            subject(:produce) do
              activity_log.produce(rate_card, "rate_card.updated") do
                added_rate
                BaseService::Result.new
              end
            end

            let(:added_rate) { create(:rate_card_rate, organization:, rate_card:, code: "later", effective_from: Time.zone.parse("2023-05-01")) }

            it "logs the rates as the only change" do
              produce

              expect(produced_payload[:activity_object_changes]).to eq(
                rates: [
                  rate_payloads,
                  [
                    rate_payload(added_rate, code: "later", effective_from: "2023-05-01T00:00:00Z", status: "pending"),
                    *rate_payloads
                  ]
                ]
              )
            end
          end
        end

        context "with a contract" do
          let(:record) { contract }
          let(:activity_type) { "contract.created" }
          let(:customer) { create(:customer, organization:, external_id: "acme") }
          let(:contract) do
            create(
              :contract,
              organization:,
              customer:,
              external_id: "acme-2023",
              code: "default",
              name: "Acme 2023",
              purchase_order_number: "PO-42",
              started_at: Time.current
            )
          end

          before do
            create(:contract_rate_card, organization:, contract:)
            create(:contract_applied_tax, organization:, contract:, tax: vat, created_at: 2.minutes.ago)
          end

          it "serializes the contract with its taxes, without the count of its rate cards" do
            produce

            expect(produced_payload[:activity_object]).to eq(
              lago_id: contract.id,
              external_id: "acme-2023",
              code: "default",
              lago_customer_id: customer.id,
              external_customer_id: "acme",
              name: "Acme 2023",
              plan_code: nil,
              sync_from_plan: false,
              currency: "EUR",
              status: "active",
              consolidate_invoice: true,
              purchase_order_number: "PO-42",
              billing_anchor_date: nil,
              effective_billing_anchor_date: "2023-03-22",
              started_at: timestamp,
              ended_at: nil,
              terminated_at: nil,
              canceled_at: nil,
              skip_invoice_custom_sections: false,
              connections: {
                payment: {behavior: "inherit", code: nil},
                tax: {behavior: "inherit", code: nil},
                accounting: {behavior: "inherit", code: nil},
                crm: {behavior: "inherit", code: nil}
              },
              created_at: timestamp,
              updated_at: timestamp,
              taxes: [vat_v2_payload]
            )
          end

          context "when its taxes change" do
            subject(:produce) do
              activity_log.produce(contract, "contract.updated") do
                # Listed by their links, the latest first.
                create(:contract_applied_tax, organization:, contract:, tax: gst, created_at: 1.minute.ago)
                BaseService::Result.new
              end
            end

            it "logs the taxes as the only change" do
              produce

              expect(produced_payload[:activity_object_changes]).to eq(
                taxes: [[vat_v2_payload], [gst_v2_payload, vat_v2_payload]]
              )
            end
          end
        end

        context "with a catalog invoice" do
          let(:record) { create(:invoice, organization:, customer: create(:customer, organization:), invoice_type: :contract) }
          let(:activity_type) { "invoice.created" }

          it "serializes the v2 body its webhooks send, with its applied wallet credits" do
            produce

            webhook_body = V2::InvoiceSerializer.new(record, webhook: true).serialize
            expect(webhook_body).not_to include(:applied_wallet_credits)
            expected = webhook_body.merge(applied_wallet_credits: [])
            expect(produced_payload[:activity_object]).to eq(JSON.parse(expected.to_json, symbolize_names: true))
            expect(produced_payload[:activity_object]).to include(:contracts)
            expect(produced_payload[:activity_object]).not_to include(:subscriptions, :billing_periods, :fees)
          end

          context "when a contract wallet paid it" do
            let(:wallet) do
              create(:catalog_wallet, organization:, customer: record.customer, code: "api_credits", tax_application: :tax_on_consumption)
            end
            let(:debit) { create(:catalog_wallet_transaction, :invoice_application, organization:, invoice: record, catalog_wallet: wallet) }

            before do
              {0 => 1_250, 5_000 => 4_000}.each do |purchase_amount_cents, credit_amount_cents|
                funding = create(:catalog_wallet_transaction, organization:, catalog_wallet: wallet, purchase_amount_cents:)
                create(:catalog_wallet_consumption, organization:, inbound_transaction: funding, outbound_transaction: debit, fee: nil,
                  credit_amount_cents:)
              end
            end

            it "splits the applied credits between free and purchased" do
              produce

              expect(produced_payload[:activity_object][:applied_wallet_credits]).to eq([{
                lago_wallet_id: wallet.id,
                wallet_code: "api_credits",
                tax_application: "tax_on_consumption",
                free_credit_amount: "12.50",
                purchased_credit_amount: "40.00",
                total_credit_amount: "52.50"
              }])
            end
          end
        end

        context "with a credit purchase invoice" do
          let(:record) do
            create(
              :invoice,
              :credit_purchase,
              organization:,
              customer:,
              number: "LAG-2023-001",
              issuing_date: Date.new(2023, 3, 22),
              payment_due_date: Date.new(2023, 3, 22),
              fees_amount_cents: 8_000,
              sub_total_excluding_taxes_amount_cents: 8_000,
              sub_total_including_taxes_amount_cents: 8_000,
              total_amount_cents: 8_000
            )
          end
          let(:activity_type) { "invoice.created" }
          let(:customer) { create(:customer, organization:, external_id: "acme") }
          let(:contract) { create(:contract, organization:, customer:, external_id: "acme-2023") }
          let(:wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "api_credits") }
          let(:entry) do
            create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, purchase_amount_cents: 8_000, credit_amount_cents: 10_000)
          end
          let(:fee) do
            create(
              :credit_purchase_fee,
              invoice: record,
              wallet_transaction: entry,
              amount_cents: 8_000,
              precise_amount_cents: BigDecimal("8000"),
              amount_currency: "EUR",
              units: 100,
              unit_amount_cents: 80,
              precise_unit_amount: BigDecimal("0.8")
            )
          end

          before { fee }

          it "serializes the v2 body its webhooks send, with its purchase fee" do
            produce

            expect(produced_payload[:activity_object]).to eq(
              lago_id: record.id,
              number: "LAG-2023-001",
              invoice_type: "credit_purchase",
              status: "finalized",
              payment_status: "pending",
              billing_entity_code: record.billing_entity.code,
              lago_customer_id: customer.id,
              external_customer_id: "acme",
              currency: "EUR",
              issuing_date: "2023-03-22",
              payment_due_date: "2023-03-22",
              payment_overdue: false,
              payment_dispute_lost_at: nil,
              purchase_order_number: nil,
              fees_amount_cents: 8_000,
              sub_total_excluding_taxes_amount_cents: 8_000,
              taxes_amount_cents: 0,
              sub_total_including_taxes_amount_cents: 8_000,
              credit_notes_amount_cents: 0,
              total_amount_cents: 8_000,
              total_offsetted_credit_note_amount_cents: 0,
              total_paid_amount_cents: 0,
              total_due_amount_cents: 8_000,
              pdf_url: nil,
              xml_url: nil,
              voided_at: nil,
              created_at: timestamp,
              updated_at: timestamp,
              fees: [
                {
                  lago_id: fee.id,
                  lago_invoice_id: record.id,
                  fee_type: "credit_purchase",
                  lago_customer_id: customer.id,
                  external_customer_id: "acme",
                  lago_contract_id: contract.id,
                  external_contract_id: "acme-2023",
                  lago_wallet_id: wallet.id,
                  wallet_code: "api_credits",
                  lago_wallet_transaction_id: entry.id,
                  lago_product_id: nil,
                  product_code: nil,
                  lago_product_category_id: nil,
                  product_category_code: nil,
                  lago_product_filter_id: nil,
                  product_filter_code: nil,
                  lago_rate_card_id: nil,
                  rate_card_code: nil,
                  lago_rate_id: nil,
                  rate_code: nil,
                  lago_rate_override_id: nil,
                  lago_true_up_parent_fee_id: nil,
                  lago_true_up_fee_id: nil,
                  event_transaction_id: nil,
                  display_on_invoice: nil,
                  product_invoice_display_name: nil,
                  product_category_invoice_display_name: nil,
                  product_filter_invoice_display_name: nil,
                  filters: nil,
                  billing_timing: "arrears",
                  grouped_by: {},
                  from_datetime: nil,
                  to_datetime: nil,
                  currency: "EUR",
                  units: "100.0",
                  total_aggregated_units: nil,
                  events_count: nil,
                  unit_amount_cents: 80,
                  precise_unit_amount_cents: "80.0",
                  amount_cents: 8_000,
                  wallet_credits_before_tax_amount_cents: 0,
                  wallet_credits_after_tax_amount_cents: 0,
                  sub_total_excluding_taxes_amount_cents: 8_000,
                  taxes_amount_cents: 0,
                  sub_total_including_taxes_amount_cents: 8_000,
                  credit_notes_amount_cents: 0,
                  total_amount_cents: 8_000,
                  amount_details: {},
                  pricing_unit_details: nil,
                  payment_status: "pending",
                  succeeded_at: nil,
                  failed_at: nil,
                  refunded_at: nil,
                  created_at: timestamp,
                  updated_at: timestamp,
                  deleted_at: nil
                }
              ],
              applied_taxes: [],
              contracts: [],
              applied_invoice_custom_sections: [],
              error_details: []
            )
          end
        end

        context "with a subscription invoice" do
          let(:record) { create(:invoice, organization:, customer: create(:customer, organization:)) }
          let(:activity_type) { "invoice.created" }

          it "keeps the v1 body" do
            produce

            expect(produced_payload[:activity_object]).to include(:subscriptions, :billing_periods, :fees)
            expect(produced_payload[:activity_object]).not_to include(:contracts)
          end
        end

        context "with a contract applied rate card" do
          let(:record) { contract_rate_card }
          let(:activity_type) { "contract_rate_card.created" }
          let(:contract_rate_card) do
            create(
              :contract_rate_card,
              organization:,
              contract: create(:contract, organization:, external_id: "acme-2023"),
              rate_card: create(:rate_card, organization:, code: "api_eu", product: create(:product, organization:, code: "api"))
            )
          end

          before { create(:rate_phase, organization:, plan_rate_card: nil, contract_rate_card:) }

          it "serializes the card, without the count of its rate phases" do
            produce

            expect(produced_payload[:activity_object]).to eq(
              lago_id: contract_rate_card.id,
              external_contract_id: "acme-2023",
              rate_card_code: "api_eu",
              product_code: "api",
              product_filter_code: nil,
              units: nil,
              scheduled_units: nil,
              scheduled_units_effective_at: nil,
              effective_date: "2023-03-22",
              billing_anchor_date: "2023-03-22",
              billing_scope: "cycle",
              next_billing_at: timestamp,
              created_at: timestamp,
              updated_at: timestamp,
              deleted_at: nil
            )
          end
        end
      end

      context "when the object is deleted" do
        it "does not set activity_object_changes" do
          allow(CurrentContext).to receive(:source).and_return(nil)
          activity_log.produce(coupon, "coupon.deleted", activity_id: "activity-id") { BaseService::Result.new }

          expect(karafka_producer).to have_received(:produce_async).with(
            topic: "activity_logs",
            key: "#{organization.id}--activity-id",
            payload: {
              activity_source: "system",
              api_key_id: api_key.id,
              user_id: nil,
              activity_type: "coupon.deleted",
              activity_id: "activity-id",
              logged_at: Time.current.iso8601[...-1],
              created_at: Time.current.iso8601[...-1],
              resource_id: coupon.id,
              resource_type: "Coupon",
              organization_id: organization.id,
              activity_object: V1::CouponSerializer.new(coupon).serialize,
              activity_object_changes: {},
              external_customer_id: nil,
              external_subscription_id: nil
            }.to_json
          )
        end
      end

      context "when the block creates the object" do
        before { allow(V1::CouponSerializer).to receive(:new).and_call_original }

        it "serializes the object once, for the logged object, as no change is logged" do
          activity_log.produce(coupon, "coupon.created", activity_id: "activity-id") { BaseService::Result.new }

          expect(V1::CouponSerializer).to have_received(:new).once
          expect(karafka_producer).to have_received(:produce_async).with(**serialized_coupon)
        end
      end

      context "when the object is nil" do
        it "does not produce the event" do
          activity_log.produce(nil, "coupon.created") { BaseService::Result.new }
          expect(karafka_producer).not_to have_received(:produce_async)
        end
      end

      context "when membership does not belong to the organization" do
        before do
          membership.update!(organization_id: create(:organization).id)
          allow(CurrentContext).to receive(:api_key_id).and_return(nil)
          allow(CurrentContext).to receive(:membership).and_return("organization_id/#{membership.id}")
        end

        it "does not set user_id" do
          activity_log.produce(coupon, "coupon.created", activity_id: "activity-id") { BaseService::Result.new }

          expect(karafka_producer).to have_received(:produce_async).with(
            topic: "activity_logs",
            key: "#{organization.id}--activity-id",
            payload: {
              activity_source: "api",
              api_key_id: nil,
              user_id: nil,
              activity_type: "coupon.created",
              activity_id: "activity-id",
              logged_at: Time.current.iso8601[...-1],
              created_at: Time.current.iso8601[...-1],
              resource_id: coupon.id,
              resource_type: "Coupon",
              organization_id: organization.id,
              activity_object: V1::CouponSerializer.new(coupon).serialize,
              activity_object_changes: {},
              external_customer_id: nil,
              external_subscription_id: nil
            }.to_json
          )
        end
      end

      context "when after_commit is true" do
        let(:result) { BaseService::Result.new }

        it "produces the event on kafka after the commit" do
          ApplicationRecord.transaction do
            produce_result = activity_log.produce(coupon, "coupon.created", activity_id: "activity-id", after_commit: true) { result }

            expect(produce_result).to eq(result)
            expect(karafka_producer).not_to have_received(:produce_async)
          end

          expect(karafka_producer).to have_received(:produce_async).with(
            **serialized_coupon
          )
        end
      end

      [
        {exception: WaterDrop::Errors::ProduceError, message: "#<Rdkafka::RdkafkaError: Local: Unknown topic (unknown_topic)>", level: :error},
        {exception: WaterDrop::Errors::MessageInvalidError, message: "Message is too large", level: :warning}
      ].each do |error_context|
        exception = error_context[:exception]
        message = error_context[:message]
        level = error_context[:level]
        context "when producer raises #{exception}" do
          subject(:produce) { activity_log.produce(coupon, "coupon.created", activity_id: "activity-id") { result } }

          let(:result) { BaseService::Result.new }

          before do
            allow(karafka_producer).to receive(:produce_async).and_raise(exception.new(message))
          end

          context "when sentry is configured", :sentry do
            it "captures the exception with the #{level} level and returns false" do
              expect(produce).to be result
              expect(sentry_events).to include_sentry_event(exception: exception, message: message)
              expect(sentry_events.last.level).to eq(level)
            end
          end

          context "when sentry is not configured" do
            it "re-raises the error" do
              expect { produce }.to raise_error(exception, message)
              expect(sentry_events).to be_empty
            end
          end
        end
      end
    end

    context "when kafka is not configured" do
      before do
        ENV["LAGO_KAFKA_BOOTSTRAP_SERVERS"] = nil
        ENV["LAGO_KAFKA_ACTIVITY_LOGS_TOPIC"] = nil
      end

      it "does not produce message" do
        activity_log.produce(coupon, "coupon.created") { BaseService::Result.new }
        expect(karafka_producer).not_to have_received(:produce_async)
      end

      it "reloads the object without serializing it to compute changes" do
        allow(V1::CouponSerializer).to receive(:new).and_call_original

        activity_log.produce(coupon, "coupon.updated") do
          Coupon.find(coupon.id).update!(name: "new name")
          BaseService::Result.new
        end

        expect(coupon.name).to eq("new name")
        expect(V1::CouponSerializer).not_to have_received(:new)
      end
    end
  end

  describe ".available?" do
    subject { activity_log.available? }

    context "without clickhouse" do
      before do
        ENV["LAGO_CLICKHOUSE_ENABLED"] = nil
      end

      it { is_expected.to be_falsey }
    end

    context "without kafka vars" do
      before do
        ENV["LAGO_KAFKA_BOOTSTRAP_SERVERS"] = nil
        ENV["LAGO_KAFKA_ACTIVITY_LOGS_TOPIC"] = nil
        ENV["LAGO_CLICKHOUSE_ENABLED"] = "true"
      end

      it { is_expected.to be_falsey }
    end

    context "with everything configured", :kafka_configured do
      before do
        ENV["LAGO_CLICKHOUSE_ENABLED"] = "true"
      end

      it { is_expected.to be_truthy }
    end
  end

  describe "#object_serialized" do
    subject(:method_call) do
      activity_log.new(object, activity_type).send(:object_serialized)
    end

    let(:object) { create(:credit_note, organization:) }
    let(:activity_type) { "object.created" }

    let(:serialized_object) do
      V1::CreditNoteSerializer.new(
        object, root_name: :credit_note, includes: Utils::ActivityLog::SERIALIZED_INCLUDED_OBJECTS[:credit_note]
      ).serialize
    end

    it "returns the serialized object" do
      expect(subject).to eq(serialized_object)
    end

    context "when the object is an invoice" do
      let(:object) { create(:invoice, organization:) }

      let(:serialized_object) do
        V1::InvoiceSerializer.new(
          object, root_name: :invoice, includes: Utils::ActivityLog::SERIALIZED_INCLUDED_OBJECTS[:invoice] - [:fees]
        ).serialize
      end

      before do
        stub_const("Utils::ActivityLog::MAX_SERIALIZED_FEES", 2)
        create_list(:fee, 3, invoice: object)
      end

      it "returns the serialized invoice without fees" do
        expect(subject).to eq(serialized_object)
      end
    end

    context "when the object is a plan" do
      let_it_be(:object, refind: true) { create(:plan, organization:) }

      let(:serialized_object) do
        V1::PlanSerializer.new(
          object, root_name: :invoice, includes: Utils::ActivityLog::SERIALIZED_INCLUDED_OBJECTS[:plan] - [:charges]
        ).serialize
      end

      context "with many charges" do
        before do
          stub_const("Utils::ActivityLog::MAX_SERIALIZED_CHARGES", 2)
          create_list(:standard_charge, 3, plan: object)
        end

        it "returns the serialized plan without charges" do
          expect(subject).to eq(serialized_object)
        end
      end

      context "with many charge filters" do
        before do
          stub_const("Utils::ActivityLog::MAX_SERIALIZED_CHARGE_FILTERS", 2)
          charge = create(:standard_charge, plan: object)
          create_list(:charge_filter, 3, charge:)
        end

        it "returns the serialized plan without charges" do
          expect(subject).to eq(serialized_object)
        end
      end
    end

    context "when the object is a rate card" do
      let(:object) { create(:rate_card, organization:) }
      let(:tax) { create(:tax, organization:) }
      let(:active_rate) { create(:rate_card_rate, rate_card: object, organization:, effective_from: Time.current.beginning_of_day) }

      before do
        active_rate
        create(:rate_card_applied_tax, rate_card: object, tax:, organization:)
      end

      it "serializes the taxes" do
        expect(method_call[:taxes].pluck(:code)).to eq([tax.code])
      end

      context "when the rate card is deleted" do
        let(:activity_type) { "rate_card.deleted" }

        it "includes rates and assigned taxes without an active rate field" do
          expect(method_call).not_to have_key(:active_rate)
          expect(method_call[:rates].map { |rate| rate[:lago_id] }).to eq([active_rate.id])
          expect(method_call[:taxes].map { |item| item[:lago_id] }).to eq([tax.id])
        end
      end
    end

    context "when the object is a catalog plan" do
      let(:object) { create(:catalog_plan, organization:) }
      let(:tax) { create(:tax, organization:) }

      before { create(:plan_applied_tax, :catalog_plan, catalog_plan: object, tax:, organization:) }

      it "serializes the taxes" do
        expect(method_call[:taxes].pluck(:code)).to eq([tax.code])
      end
    end

    context "when the object is a subscription" do
      let(:object) { create(:subscription, organization:, plan:) }
      let(:serialized_object) do
        V1::SubscriptionSerializer.new(
          object, root_name: :invoice, includes: [{plan: Utils::ActivityLog::SERIALIZED_INCLUDED_OBJECTS[:plan] - %i[charges fixed_charges]}]
        ).serialize
      end

      let_it_be(:plan, refind: true) { create(:plan, organization:) }

      context "with many charges" do
        before do
          stub_const("Utils::ActivityLog::MAX_SERIALIZED_CHARGES", 2)
          create_list(:standard_charge, 3, plan:)
          create(:fixed_charge, plan:, organization:)
        end

        it "returns the serialized subscription with plan excluding charges and fixed charges" do
          expect(subject).to eq(serialized_object)
          expect(subject[:plan]).not_to have_key(:fixed_charges)
        end
      end

      context "with many charge filters" do
        before do
          stub_const("Utils::ActivityLog::MAX_SERIALIZED_CHARGE_FILTERS", 2)
          charge = create(:standard_charge, plan:)
          create_list(:charge_filter, 3, charge:)
        end

        it "returns the serialized plan without charges" do
          expect(subject).to eq(serialized_object)
        end
      end
    end
  end

  describe "#serializer_includes" do
    subject(:method_call) do
      activity_log.new(object, serializer_activity_type).send(:serializer_includes, root_name)
    end

    let(:serializer_activity_type) { "object.created" }
    let(:root_name) { object.class.name.underscore.to_sym }

    context "when object is not an invoice" do
      let(:object) { create(:credit_note, organization:) }

      let(:serialized_includes) { Utils::ActivityLog::SERIALIZED_INCLUDED_OBJECTS[:credit_note] }

      it "returns the default includes for the object" do
        expect(method_call).to eq(serialized_includes)
      end
    end

    context "when object is a plan rate card" do
      let(:object) { create(:plan_rate_card, organization:) }

      context "when the activity updates the card" do
        let(:serializer_activity_type) { "plan_rate_card.updated" }

        it "includes the ordered phase sequence for the audit snapshot" do
          expect(method_call).to eq([:rate_phases])
        end
      end

      it "does not include phases for a non-update activity" do
        expect(method_call).to eq([])
      end
    end

    context "when object is a quote" do
      let(:object) { create(:quote, organization:) }

      it "includes the owners" do
        expect(method_call).to eq(%i[owners])
      end
    end

    context "when object is a quote version" do
      let(:object) { create(:quote_version, organization:) }

      it "includes the billing items but not the content" do
        expect(method_call).to eq(%i[billing_items])
      end
    end

    context "when object is a rate card" do
      let(:object) { create(:rate_card, organization:) }

      it "includes rates and taxes" do
        expect(method_call).to eq(%i[rates taxes])
      end
    end

    context "when object is an invoice" do
      let(:object) { create(:invoice, organization:) }

      context "when invoice has more fees than the limit" do
        let(:serializer_includes) { Utils::ActivityLog::SERIALIZED_INCLUDED_OBJECTS[:invoice] - [:fees] }

        before do
          stub_const("Utils::ActivityLog::MAX_SERIALIZED_FEES", 2)
          create_list(:fee, 3, invoice: object)
        end

        it "excludes fees from the includes" do
          expect(subject).to eq(serializer_includes)
        end
      end

      context "when invoice has fewer or equal fees than the limit" do
        let(:serializer_includes) { Utils::ActivityLog::SERIALIZED_INCLUDED_OBJECTS[:invoice] }

        before do
          stub_const("Utils::ActivityLog::MAX_SERIALIZED_FEES", 2)
          create_list(:fee, 2, invoice: object)
        end

        it "includes fees in the includes" do
          expect(subject).to eq(serializer_includes)
        end
      end
    end

    context "when object is a plan" do
      let_it_be(:object, refind: true) { create(:plan, organization:) }

      context "when plan has more charges than the limit" do
        let(:serializer_includes) { Utils::ActivityLog::SERIALIZED_INCLUDED_OBJECTS[:plan] - [:charges] }

        before do
          stub_const("Utils::ActivityLog::MAX_SERIALIZED_CHARGES", 2)
          create_list(:standard_charge, 3, plan: object)
        end

        it "excludes charges from the includes" do
          expect(subject).to eq(serializer_includes)
        end
      end

      context "when plan has fewer charges than the limit" do
        let(:serializer_includes) { Utils::ActivityLog::SERIALIZED_INCLUDED_OBJECTS[:plan] }

        before { create_list(:standard_charge, 2, plan: object) }

        it "includes charges in the includes" do
          expect(subject).to eq(serializer_includes)
        end
      end

      context "when plan has more charge filters than the limit" do
        let(:serializer_includes) { Utils::ActivityLog::SERIALIZED_INCLUDED_OBJECTS[:plan] - [:charges] }

        before do
          stub_const("Utils::ActivityLog::MAX_SERIALIZED_CHARGE_FILTERS", 2)
          charge = create(:standard_charge, plan: object)
          create_list(:charge_filter, 3, charge:)
        end

        it "excludes charges from the includes" do
          expect(subject).to eq(serializer_includes)
        end
      end

      context "when plan has fewer charge filters than the limit" do
        let(:serializer_includes) { Utils::ActivityLog::SERIALIZED_INCLUDED_OBJECTS[:plan] }

        before do
          charge = create(:standard_charge, plan: object)
          create_list(:charge_filter, 3, charge:)
        end

        it "excludes charges from the includes" do
          expect(subject).to eq(serializer_includes)
        end
      end
    end

    context "when object is a subscription" do
      let(:object) { create(:subscription, organization:, plan:) }

      let_it_be(:plan, refind: true) { create(:plan, organization:) }

      context "when subscription's plan has more charges than the limit" do
        let(:serializer_includes) { [{plan: Utils::ActivityLog::SERIALIZED_INCLUDED_OBJECTS[:plan] - %i[charges fixed_charges]}] }

        before do
          stub_const("Utils::ActivityLog::MAX_SERIALIZED_CHARGES", 2)
          create_list(:standard_charge, 3, plan:)
        end

        it "excludes charges from the includes" do
          expect(subject).to eq(serializer_includes)
        end
      end

      context "when subscription's plan has fewer charges than the limit" do
        let(:serializer_includes) { Utils::ActivityLog::SERIALIZED_INCLUDED_OBJECTS[:subscription] }

        before { create_list(:standard_charge, 2, plan:) }

        it "includes charges in the includes" do
          expect(subject).to eq(serializer_includes)
        end
      end

      context "when subscription's plan has more charge filters than the limit" do
        let(:serializer_includes) { [{plan: Utils::ActivityLog::SERIALIZED_INCLUDED_OBJECTS[:plan] - %i[charges fixed_charges]}] }

        before do
          stub_const("Utils::ActivityLog::MAX_SERIALIZED_CHARGE_FILTERS", 2)
          charge = create(:standard_charge, plan:)
          create_list(:charge_filter, 3, charge:)
        end

        it "excludes charges from the includes" do
          expect(subject).to eq(serializer_includes)
        end
      end

      context "when subscription's plan has fewer charge filters than the limit" do
        let(:serializer_includes) { Utils::ActivityLog::SERIALIZED_INCLUDED_OBJECTS[:subscription] }

        before do
          charge = create(:standard_charge, plan:)
          create_list(:charge_filter, 2, charge:)
        end

        it "includes charges in the includes" do
          expect(subject).to eq(serializer_includes)
        end
      end
    end
  end
end
