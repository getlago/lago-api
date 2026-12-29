# frozen_string_literal: true

require "rails_helper"

RSpec.describe ::V1::InvoiceSerializer do
  subject(:serializer) { described_class.new(invoice, root_name: "invoice", includes:) }

  let(:includes) { %i[metadata error_details] }
  let(:metadata) { create(:invoice_metadata, invoice:) }
  let(:error_details1) { create(:error_detail, owner: invoice) }
  let(:error_details2) { create(:error_detail, owner: invoice, deleted_at: Time.current) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:customer) { create_default(:customer) }
  let_it_be(:invoice, refind: true) { create_default(:invoice) }

  before do
    metadata
    error_details1
    error_details2
  end

  context "with a contract invoice" do
    let(:invoice) do
      create(:invoice, organization:, customer:, invoice_type: :contract,
        prepaid_credit_before_tax_amount_cents: 100, prepaid_credit_after_tax_amount_cents: 200)
    end

    it "keeps the legacy credit separate from both wallet stages" do
      expect(JSON.parse(serializer.to_json).fetch("invoice")).to include(
        "prepaid_credit_amount_cents" => 0,
        "wallet_credit_before_tax_amount_cents" => 100,
        "wallet_credit_after_tax_amount_cents" => 200
      )
    end
  end

  it "serializes the object" do
    result = JSON.parse(serializer.to_json)

    expect(result["invoice"]).not_to include("wallet_credit_before_tax_amount_cents", "wallet_credit_after_tax_amount_cents")
    expect(result["invoice"]).to include(
      "lago_id" => invoice.id,
      "billing_entity_code" => invoice.billing_entity.code,
      "sequential_id" => invoice.sequential_id,
      "number" => invoice.number,
      "purchase_order_number" => invoice.purchase_order_number,
      "issuing_date" => invoice.issuing_date.iso8601,
      "payment_due_date" => invoice.payment_due_date.iso8601,
      "net_payment_term" => invoice.net_payment_term,
      "payment_term" => {"term_type" => "net", "days" => invoice.net_payment_term},
      "invoice_type" => invoice.invoice_type,
      "status" => invoice.status,
      "payment_status" => invoice.payment_status,
      "payment_dispute_lost_at" => invoice.payment_dispute_lost_at,
      "payment_overdue" => invoice.payment_overdue,
      "currency" => invoice.currency,
      "fees_amount_cents" => invoice.fees_amount_cents,
      "progressive_billing_credit_amount_cents" => invoice.progressive_billing_credit_amount_cents,
      "progressive_billing_trigger" => invoice.progressive_billing_trigger,
      "coupons_amount_cents" => invoice.coupons_amount_cents,
      "credit_notes_amount_cents" => invoice.credit_notes_amount_cents,
      "prepaid_credit_amount_cents" => invoice.prepaid_credit_amount_cents,
      "prepaid_granted_credit_amount_cents" => invoice.prepaid_granted_credit_amount_cents,
      "prepaid_purchased_credit_amount_cents" => invoice.prepaid_purchased_credit_amount_cents,
      "taxes_amount_cents" => invoice.taxes_amount_cents,
      "sub_total_excluding_taxes_amount_cents" => invoice.sub_total_excluding_taxes_amount_cents,
      "sub_total_including_taxes_amount_cents" => invoice.sub_total_including_taxes_amount_cents,
      "total_amount_cents" => invoice.total_amount_cents,
      "total_due_amount_cents" => invoice.total_due_amount_cents,
      "file_url" => invoice.file_url,
      "file_url_expires_at" => nil,
      "xml_url" => invoice.xml_url,
      "xml_url_expires_at" => nil,
      "web_url" => invoice.web_url,
      "error_details" => [
        {
          "lago_id" => error_details1.id,
          "error_code" => error_details1.error_code,
          "details" => error_details1.details
        }
      ],
      "version_number" => 4,
      "self_billed" => invoice.self_billed,
      "created_at" => invoice.created_at.iso8601,
      "updated_at" => invoice.updated_at.iso8601
    )

    expect(result["invoice"]["metadata"].first).to include(
      "lago_id" => metadata.id,
      "key" => metadata.key,
      "value" => metadata.value
    )
  end

  context "when invoice is a progressive_billing invoice" do
    let(:invoice) { create(:invoice, invoice_type: :progressive_billing) }
    let(:applied_usage_threshold) { create(:applied_usage_threshold, invoice:) }

    before { applied_usage_threshold }

    it "serializes the object" do
      result = JSON.parse(serializer.to_json)

      expect(result["invoice"]["applied_usage_thresholds"].count).to eq(1)
    end

    it "reports a usage threshold trigger when none was recorded" do
      result = JSON.parse(serializer.to_json)

      expect(result["invoice"]["progressive_billing_trigger"]).to eq("usage_threshold")
    end

    context "when the invoice was triggered by a wallet expiration" do
      let(:invoice) { create(:invoice, invoice_type: :progressive_billing, progressive_billing_trigger: :wallet_expiration) }

      it "serializes the recorded trigger" do
        result = JSON.parse(serializer.to_json)

        expect(result["invoice"]["progressive_billing_trigger"]).to eq("wallet_expiration")
      end
    end
  end

  context "when including billing periods" do
    let(:includes) { %i[billing_periods] }
    let(:invoice_subscription) { create(:invoice_subscription, :boundaries, invoice:) }

    before { invoice_subscription }

    it "serializes the invoice_subscription" do
      result = JSON.parse(serializer.to_json)

      expect(result["invoice"]["billing_periods"]).to be_present
    end
  end

  context "when including subscriptions with multiple subscriptions" do
    let(:includes) { %i[subscriptions billing_periods] }
    let(:subscription_zebra) { create(:subscription, customer:, plan: plan_zebra, name: nil) }
    let(:subscription_alpha) { create(:subscription, customer:, plan: plan_alpha, name: nil) }
    let(:subscription_custom) { create(:subscription, customer:, plan: plan_zebra, name: "AAA Custom") }

    let_it_be(:plan_zebra) { create_default(:plan, organization:, name: "Zebra Plan", invoice_display_name: nil) }
    let_it_be(:plan_alpha) { create_default(:plan, organization:, name: "Alpha Plan", invoice_display_name: nil) }

    before do
      create(:invoice_subscription, :boundaries, invoice:, subscription: subscription_zebra)
      create(:invoice_subscription, :boundaries, invoice:, subscription: subscription_alpha)
      create(:invoice_subscription, :boundaries, invoice:, subscription: subscription_custom)
    end

    it "orders subscriptions alphabetically by invoice_name" do
      result = JSON.parse(serializer.to_json)

      expect(result["invoice"]["subscriptions"].map { |s| s["name"] }).to eq([
        "AAA Custom",
        nil,
        nil
      ])
    end

    it "orders billing_periods alphabetically by subscription invoice_name" do
      result = JSON.parse(serializer.to_json)

      billing_period_subscription_ids = result["invoice"]["billing_periods"].pluck("lago_subscription_id")

      expect(billing_period_subscription_ids).to eq([
        subscription_custom.id,
        subscription_alpha.id,
        subscription_zebra.id
      ])
    end
  end

  context "when including subscriptions carrying connection routing" do
    let(:includes) { %i[subscriptions] }
    let(:organization) { invoice.organization }
    let(:customer) { invoice.customer }
    let(:plan) { create(:plan, organization:) }

    let(:invoice_with_three) do
      target = create(:invoice, organization:, customer:)

      3.times do
        billing_entity = create(:billing_entity, organization:)
        subscription = create(:subscription, customer:, organization:, plan:, billing_entity:, external_id: SecureRandom.uuid)
        create(:invoice_subscription, :boundaries, invoice: target, subscription:)
      end

      Invoice.find(target.id)
    end

    def capture_sql
      queries = []
      collector = ->(_name, _start, _finish, _id, payload) {
        queries << payload[:sql] unless /SCHEMA|TRANSACTION/.match?(payload[:name].to_s)
      }

      ActiveSupport::Notifications.subscribed(collector, "sql.active_record") { yield }

      queries
    end

    def serialize(target)
      JSON.parse(described_class.new(target, root_name: "invoice", includes:).to_json)
    end

    before { create(:stripe_customer, customer:, organization:, code: "stripe_us", is_default: true) }

    it "loads the routing of every subscription in a single query" do
      target = invoice_with_three

      queries = capture_sql { serialize(target) }

      expect(queries.count { |sql| sql.include?("billing_object_connections") }).to eq(1)
      expect(queries.count { |sql| sql.include?('FROM "billing_entities"') }).to eq(2)
      expect(queries.count { |sql| sql.include?("payment_provider_customers") }).to eq(1)
      expect(queries.count { |sql| sql.include?("integration_customers") }).to eq(1)
    end

    it "reports every category on each subscription" do
      result = serialize(invoice_with_three)
      connections = result["invoice"]["subscriptions"].map { |subscription| subscription["connections"] }

      expect(connections.count).to eq(3)
      connections.each do |connection|
        expect(connection.keys).to match_array(%w[payment tax accounting crm])
        expect(connection["payment"]).to eq({"behavior" => "inherit", "code" => "stripe_us"})
      end
    end
  end

  context "when includes fees" do
    let(:charge) do
      create(:standard_charge, properties: {
        "amount" => "100",
        "presentation_group_keys" => [{"value" => "department", "options" => {"display_in_invoice" => true}}]
      })
    end
    let(:fee1) do
      create(:charge_fee, charge:, invoice:, presentation_breakdowns: [build(:presentation_breakdown)], precise_coupons_amount_cents: 2000, progressive_billing_credit_amount_cents: 1500)
    end
    let(:fee2) { create(:fee, invoice:) }

    let(:includes) { %i[fees] }

    before do
      fee1
      fee2
    end

    it "returns fees and presentation breakdowns" do
      result = JSON.parse(serializer.to_json)

      expect(result["invoice"]["fees"].count).to eq(2)
      expect(result["invoice"]["fees"].first["presentation_breakdowns"]).to eq([{"presentation_by" => {"department" => "engineering"}, "units" => "60.0"}])
      expect(result["invoice"]["fees"].second["presentation_breakdowns"]).to eq([])
      expect(result["invoice"]["fees"].to_h { [it["lago_id"], it["progressive_billing_credit_amount_cents"]] })
        .to eq(fee1.id => 1500, fee2.id => 0)
    end
  end

  context "when includes fees of a credit purchase invoice" do
    subject(:serializer) { described_class.new(purchase_invoice, root_name: "invoice", includes: %i[fees]) }

    let(:purchase_invoice) { create(:invoice, :credit_purchase) }
    let(:wallet_transaction) { create(:catalog_wallet_transaction, :pending) }
    let(:fee) { create(:credit_purchase_fee, invoice: purchase_invoice, wallet_transaction:, invoice_display_name: nil) }

    before { fee }

    it "returns the credit purchase fee" do
      result = JSON.parse(serializer.to_json)

      expect(result["invoice"]["fees"]).to eq([JSON.parse(::V1::FeeSerializer.new(fee).serialize.to_json)])
      expect(result["invoice"]["fees"].sole["item"]).to eq(
        "type" => "credit_purchase",
        "code" => "credit_purchase",
        "name" => "credit_purchase",
        "description" => "credit_purchase",
        "invoice_display_name" => "credit_purchase",
        "filters" => nil,
        "filter_invoice_display_name" => nil,
        "lago_item_id" => wallet_transaction.id,
        "item_type" => "CatalogWalletTransaction",
        "grouped_by" => {}
      )
    end
  end

  context "when the tax was deleted" do
    let(:includes) { %i[applied_taxes] }

    it "still return the tax_id" do
      organization = invoice.organization
      tax = create(:tax, organization:)
      create(:invoice_applied_tax, invoice:, tax:)

      tax.discard!
      invoice.reload
      result = JSON.parse(serializer.to_json)

      expect(result["invoice"]["applied_taxes"].sole["lago_tax_id"]).to be_present
    end
  end

  context "with an x402 payment link" do
    subject(:serializer) { described_class.new(x402_invoice, root_name: "invoice") }

    let(:x402_customer) { create(:customer) }
    let(:x402_invoice) { create(:invoice, customer: x402_customer, x402_payment_token: "ab" * 32) }

    context "without x402 payments" do
      it "omits x402_payment_url" do
        expect(JSON.parse(serializer.to_json)["invoice"]).not_to have_key("x402_payment_url")
      end
    end

    context "with x402 payments enabled" do
      let(:x402_customer) { create(:customer, organization: create(:organization, feature_flags: ["x402_payments"])) }

      context "without premium" do
        it "omits x402_payment_url" do
          expect(JSON.parse(serializer.to_json)["invoice"]).not_to have_key("x402_payment_url")
        end
      end

      context "with premium", :premium do
        it "serializes x402_payment_url" do
          expect(JSON.parse(serializer.to_json)["invoice"]["x402_payment_url"]).to eq(x402_invoice.x402_payment_url)
        end

        context "without a minted link" do
          let(:x402_invoice) { create(:invoice, customer: x402_customer) }

          it "serializes a null x402_payment_url" do
            expect(JSON.parse(serializer.to_json)["invoice"]).to include("x402_payment_url" => nil)
          end
        end
      end
    end
  end

  context "with attached documents" do
    before do
      invoice.file.attach(io: File.open(Rails.root.join("spec/fixtures/blank.pdf")), filename: "invoice.pdf")
      invoice.xml_file.attach(io: File.open(Rails.root.join("spec/fixtures/blank.xml")), filename: "invoice.xml")
    end

    it "serializes expiring urls with their expiry" do
      result = JSON.parse(serializer.to_json)["invoice"]
      expires_at = invoice.document_url_expires_at.iso8601

      expect(result["file_url"]).to include("/documents/")
      expect(result["xml_url"]).to include("/documents/")
      expect(result).to include("file_url_expires_at" => expires_at, "xml_url_expires_at" => expires_at)
    end
  end
end
