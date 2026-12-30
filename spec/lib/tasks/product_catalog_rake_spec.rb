# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe "product_catalog:reset" do # rubocop:disable RSpec/DescribeClass
  let(:task) { Rake::Task["product_catalog:reset"] }

  let(:organization) { create(:organization, :sandbox, name: "Acme sandbox") }
  let(:customer) { create(:customer, organization:) }

  let(:billable_metric) { create(:billable_metric, organization:, code: "seats") }
  let(:metric_filter) { create(:billable_metric_filter, organization:, billable_metric:, key: "region", values: %w[eu us]) }
  let(:product) { create(:product, organization:, billable_metric:, code: "seats-product") }
  let(:product_filter) { create(:product_filter, organization:, product:, code: "eu-seats") }
  let(:filter_value) { create(:product_filter_value, organization:, product_filter:, billable_metric_filter: metric_filter, value: "eu") }
  let(:rate_card) { create(:rate_card, organization:, product:, product_filter:, code: "seats-card") }
  let(:rate) { create(:rate_card_rate, organization:, rate_card:) }

  let(:catalog_plan) { create(:catalog_plan, organization:, code: "pro") }
  let(:plan_rate_card) { create(:plan_rate_card, organization:, catalog_plan:, rate_card:) }
  let(:plan_override) { create(:rate_override, organization:) }
  let(:plan_phase) { create(:rate_phase, organization:, plan_rate_card:, rate_override_id: plan_override.id) }
  let(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:) }
  let(:credit_allocation) { create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product:) }

  let(:feature) { create(:feature, organization:, code: "sso") }
  let(:privilege) { create(:privilege, organization:, feature:) }
  let(:entitlement) { create(:entitlement, :catalog_plan, organization:, feature:, catalog_plan:) }
  let(:entitlement_value) { create(:entitlement_value, organization:, entitlement:, privilege:) }

  let(:contract) { create(:contract, :terminated, organization:, customer:, catalog_plan:) }
  let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card:) }
  let(:contract_override) { create(:rate_override, organization:) }
  let(:contract_phase) do
    create(:rate_phase, :contract_level, organization:, contract_rate_card:, rate_override_id: contract_override.id)
  end
  let(:contract_alert) { create(:contract_usage_units_alert, organization:, contract_external_id: contract.external_id, product:) }
  let(:contract_entitlement) { create(:entitlement, :contract, organization:, feature:, contract:) }
  let(:feature_removal) { create(:subscription_feature_removal, :contract, organization:, feature:, contract:) }

  let(:metric_alert) do
    create(:billable_metric_current_usage_units_alert, organization:, billable_metric:, subscription_external_id: "sub-1")
  end
  let(:plan_wallet_alert) { create(:plan_wallet_alert, organization:, plan_wallet:) }
  let(:plan_wallet_threshold) { create(:catalog_wallet_alert_threshold, :template, plan_wallet_alert:) }
  let(:contract_amount_alert) { create(:contract_usage_amount_alert, organization:, contract_external_id: contract.external_id) }
  let(:lifetime_alert) { create(:lifetime_usage_amount_alert, organization:, subscription_external_id: "sub-1") }
  let(:invoice) { create(:invoice, organization:, customer:, invoice_type: :contract) }
  let(:fee) do
    create(:product_fee, organization:, invoice:, subscription: nil, contract:, contract_rate_card:, rate_card_rate: rate, product_filter:)
  end

  let(:catalog) { [catalog_plan, rate_card, product, product_filter, billable_metric, feature] }
  let(:nested) do
    [
      plan_rate_card, plan_override, plan_phase, plan_wallet, credit_allocation, rate, metric_filter, privilege,
      entitlement, entitlement_value, contract_entitlement, feature_removal, contract_alert, metric_alert
    ]
  end
  # Deleted for good, as the services that delete an alert do
  let(:erased) { [*contract_alert.thresholds, *metric_alert.thresholds, plan_wallet_alert, plan_wallet_threshold] }
  let(:history) do
    [
      customer, contract, contract_rate_card, contract_override, contract_phase, filter_value, invoice, fee,
      contract_amount_alert, *contract_amount_alert.thresholds, lifetime_alert, *lifetime_alert.thresholds
    ]
  end

  # Its live contract and v1 plan would block a reset of its own
  let(:other_organization) { create(:organization) }
  let(:other_catalog) do
    [
      create(:catalog_plan, organization: other_organization, code: "pro"),
      create(:rate_card, organization: other_organization, code: "seats-card"),
      create(:feature, organization: other_organization, code: "sso"),
      create(:plan, organization: other_organization),
      create(:contract, organization: other_organization, customer: create(:customer, organization: other_organization), status: :active)
    ]
  end
  let(:other_alerts) do
    contract_alert = create(:contract_usage_units_alert, organization: other_organization)
    metric_alert = create(:billable_metric_current_usage_units_alert, organization: other_organization)
    [
      contract_alert, *contract_alert.thresholds, metric_alert, *metric_alert.thresholds,
      create(:plan_wallet_alert, organization: other_organization)
    ]
  end

  before do
    Rake.application.rake_require("tasks/product_catalog")
    Rake::Task.define_task(:environment)
    task.reenable

    catalog
    nested
    erased
    history
    other_catalog
    other_alerts
    # Billing clears the clock of a card once nothing is left to bill
    contract_rate_card.update!(next_billing_at: nil)

    ENV["ORGANIZATION_ID"] = organization.id
  end

  def deleted_ats(records)
    records.map { |record| record.class.unscoped.where(id: record.id).pick(:deleted_at) }
  end

  def remaining(records)
    records.select { |record| record.class.exists?(record.id) }
  end

  def render_fee
    V2::FeeSerializer.new(Fee.find(fee.id)).serialize
  end

  it "lists what it would delete and deletes nothing" do
    expect { task.invoke }.to output(
      a_string_including(
        "Acme sandbox (#{organization.id}, sandbox) [DRY RUN]",
        "plan code=pro id=#{catalog_plan.id}",
        "rate_card code=seats-card id=#{rate_card.id}",
        "product code=seats-product id=#{product.id}",
        "product_filter code=eu-seats id=#{product_filter.id}",
        "billable_metric code=seats id=#{billable_metric.id}",
        "feature code=sso id=#{feature.id}",
        "Done [DRY RUN]. To delete: plan=1 rate_card=1 product=1 product_filter=1 billable_metric=1 feature=1."
      )
    ).to_stdout

    expect(deleted_ats(catalog + nested)).to all(be_nil)
    expect(remaining(erased)).to eq(erased)
  end

  context "without a known organization" do
    before { ENV["ORGANIZATION_ID"] = SecureRandom.uuid }

    it "stops" do
      expect { task.invoke }.to raise_error(SystemExit).and output(/ORGANIZATION_ID is missing or unknown/).to_stderr
    end
  end

  context "when DRY_RUN is false" do
    before do
      ENV["DRY_RUN"] = "false"
      ENV["ORGANIZATION_NAME"] = "Acme sandbox"
    end

    it "soft-deletes the catalog of the organization only" do
      expect { task.invoke }.to output(
        a_string_including("Done [LIVE]. Deleted: plan=1 rate_card=1 product=1 product_filter=1 billable_metric=1 feature=1.")
      ).to_stdout

      expect(deleted_ats(catalog + nested)).to all(be_present)
      expect(remaining(erased)).to be_empty
      expect(remaining(other_catalog + other_alerts)).to eq(other_catalog + other_alerts)
    end

    it "keeps the contracts and invoices, which render as before" do
      rendered_fee = render_fee

      expect { task.invoke }.to output.to_stdout

      expect(history.map { |record| record.class.find(record.id) }).to eq(history)
      expect(rendered_fee).to include(rate_card_code: "seats-card", product_code: "seats-product", filters: {"region" => ["eu"]})
      expect(render_fee).to eq(rendered_fee)
      expect(V2::ContractSerializer.new(contract.reload, includes: %i[applied_rate_cards plan]).serialize)
        .to include(plan_code: "pro")
    end

    it "frees the codes and can run again" do
      expect { task.invoke }.to output.to_stdout

      create(:catalog_plan, organization:, code: "pro")
      create(:rate_card, organization:, product: create(:product, organization:, code: "seats-product"), code: "seats-card")
      task.reenable

      expect { task.invoke }.to output(a_string_including("Deleted: plan=1 rate_card=1 product=1")).to_stdout
      expect(organization.catalog_plans.count).to eq(0)
    end

    it "sends no webhook" do
      expect { task.invoke }.to output.to_stdout

      expect(SendWebhookJob).not_to have_been_enqueued
    end

    context "with a cached metric expression" do
      before { allow(BillableMetrics::ExpressionCacheService).to receive(:expire_cache) }

      it "expires it" do
        expect { task.invoke }.to output.to_stdout

        expect(BillableMetrics::ExpressionCacheService).to have_received(:expire_cache).with(organization.id, "seats")
      end
    end

    context "when the name does not match" do
      before { ENV["ORGANIZATION_NAME"] = "Acme" }

      it "deletes nothing" do
        expect { task.invoke }.to raise_error(SystemExit).and output(/must be the name of the organization/).to_stderr
        expect(deleted_ats(catalog)).to all(be_nil)
      end
    end

    shared_examples "a blocked reset" do |message|
      it "deletes nothing" do
        expect { expect { task.invoke }.to raise_error(SystemExit).and output(/Nothing deleted/).to_stderr }
          .to output(message).to_stdout
        expect(deleted_ats(catalog + nested)).to all(be_nil)
        expect(remaining(erased)).to eq(erased)
      end
    end

    context "when the organization is not marked as a sandbox" do
      let(:organization) { create(:organization, name: "Acme sandbox") }

      it "deletes nothing" do
        expect { task.invoke }.to raise_error(SystemExit).and output(/not marked as a sandbox/).to_stderr
        expect(deleted_ats(catalog)).to all(be_nil)
      end

      context "with ALLOW_PRODUCTION" do
        before { ENV["ALLOW_PRODUCTION"] = "true" }

        it "deletes the catalog" do
          expect { task.invoke }.to output(/production\) \[LIVE\].*Done \[LIVE\]/m).to_stdout
          expect(deleted_ats(catalog)).to all(be_present)
        end
      end
    end

    %i[draft pending active].each do |status|
      context "with a contract #{status}" do
        before { create(:contract, organization:, customer:, status:) }

        it_behaves_like "a blocked reset", /BLOCKED: 1 contracts are draft, pending or active/
      end
    end

    context "with a canceled contract" do
      before { create(:contract, :canceled, organization:, customer:, catalog_plan:) }

      it "deletes the catalog" do
        expect { task.invoke }.to output(/Done \[LIVE\]/).to_stdout
        expect(deleted_ats(catalog)).to all(be_present)
      end
    end

    context "with a terminated contract still to bill" do
      before { create(:billing_operation, organization:, customer:, contract_rate_card:) }

      it_behaves_like "a blocked reset", /BLOCKED: 1 terminated contracts are not fully billed/
    end

    context "with a terminated contract whose last period is not scheduled yet" do
      before { contract_rate_card.update!(next_billing_at: Time.current) }

      it_behaves_like "a blocked reset", /BLOCKED: 1 terminated contracts are not fully billed/
    end

    context "with a draft invoice of a terminated contract" do
      before do
        create(:billing_operation, organization:, customer:, contract_rate_card:, processed_at: Time.current,
          invoice: create(:invoice, :draft, organization:, customer:, invoice_type: :contract))
      end

      it_behaves_like "a blocked reset", /BLOCKED: 1 terminated contracts are not fully billed/
    end

    context "with a v1 plan" do
      before { create(:plan, organization:) }

      it_behaves_like "a blocked reset", /BLOCKED: 1 v1 plans exist/
    end
  end
end
