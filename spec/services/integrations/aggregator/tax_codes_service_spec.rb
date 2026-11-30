# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::TaxCodesService do
  subject(:result) { described_class.call(integration:) }

  let(:organization) { create(:organization) }
  let(:integration) { create(:quickbooks_integration, organization:, settings:) }
  let(:sandbox) { false }
  let(:realm_id) { "1234567890" }
  let(:settings) { {realm_id:, sandbox:, sync_invoices: false, sync_credit_notes: false, sync_payments: false} }
  let(:connection_id) { "quickbooks-test-connection" }
  let(:provider_config_key) { "quickbooks" }
  let(:action_url) { "https://api.nango.dev/action/trigger" }
  let(:tax_codes_query) { "SELECT * FROM TaxCode STARTPOSITION 1 MAXRESULTS 1000" }
  let(:tax_rates_query) { "SELECT * FROM TaxRate STARTPOSITION 1 MAXRESULTS 1000" }
  let(:request_headers) do
    {
      "Connection-Id" => connection_id,
      "Authorization" => "Bearer #{ENV["NANGO_SECRET_KEY"]}",
      "Provider-Config-Key" => provider_config_key
    }
  end
  let(:tax_codes_body) do
    File.read(Rails.root.join("spec/fixtures/integration_aggregator/quickbooks_tax_codes_response.json"))
  end
  let(:tax_rates_body) do
    File.read(Rails.root.join("spec/fixtures/integration_aggregator/quickbooks_tax_rates_response.json"))
  end
  let(:tax_codes_request) { stub_query(tax_codes_query, tax_codes_body) }
  let(:tax_rates_request) { stub_query(tax_rates_query, tax_rates_body) }
  let(:log_output) { StringIO.new }

  before do
    allow(Rails).to receive(:logger).and_return(ActiveSupport::Logger.new(log_output))

    tax_codes_request
    tax_rates_request
  end

  def stub_query(query, body, status: 200)
    stub_request(:post, action_url)
      .with(headers: request_headers, body: {action_name: "query-entities", input: {query:}})
      .to_return(status:, body:, headers: {"Content-Type" => "application/json"})
  end

  def records(*rows)
    {records: rows}.to_json
  end

  def tax_code(id, *rate_ids, active: true)
    code = {"Id" => id, "Name" => "Code #{id}", "Active" => active}
    return code if rate_ids.empty?

    code.merge(
      "SalesTaxRateList" => {
        "TaxRateDetail" => rate_ids.map { |rate_id| {"TaxRateRef" => {"value" => rate_id}, "TaxOrder" => 0} }
      }
    )
  end

  def stored_tax_codes
    result.tax_codes.map { |tax_code| [tax_code.external_id, tax_code.external_name, tax_code.tax_rate] }
  end

  shared_examples "a tax codes fetch failure" do
    let!(:stored_tax_code) { create(:integration_item, integration:, item_type: :tax, external_id: "1") }

    it "returns a service failure without the realm id or the Nango body and keeps the stored tax codes" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ServiceFailure)
      expect(result.error.code).to eq("tax_codes_fetch_failed")
      expect(result.error.error_message).to eq("QuickBooks tax codes fetch failed")
      expect(result.error.message).not_to include(realm_id)
      expect(result.error.message).not_to include("fake-intuit-detail")
      expect(integration.integration_items.tax.pluck(:id)).to eq([stored_tax_code.id])
    end
  end

  shared_examples "a logged Nango failure" do
    it "logs the organization and the provider config key, never the realm id, the connection id or the body" do
      result

      expect(log_output.string).to include("QuickBooks tax codes fetch failed")
      expect(log_output.string).to include(organization.id)
      expect(log_output.string).to include('"provider_config_key":"quickbooks"')
      expect(log_output.string).not_to include(realm_id)
      expect(log_output.string).not_to include(connection_id)
      expect(log_output.string).not_to include("fake-intuit-detail")
    end
  end

  it "stores the active tax codes with the total of their sales tax rates" do
    expect(result).to be_success
    expect(stored_tax_codes).to eq(
      [
        ["10", "Lago Tax", BigDecimal("0")],
        ["11", "Zero Rated", BigDecimal("0")],
        ["12", "NY City", BigDecimal("8.375")],
        ["13", "TAX", nil],
        ["14", "Broken Rate", nil]
      ]
    )
    expect(integration.integration_items.find_by(external_id: "12").tax_rate).to eq(BigDecimal("8.375"))
    expect(integration.integration_items.pluck(:item_type).uniq).to eq(["tax"])
    expect(integration.integration_items.where(external_id: "15")).not_to exist
    expect(tax_codes_request).to have_been_requested.once
    expect(tax_rates_request).to have_been_requested.once
  end

  context "when the QuickBooks throttle window has room" do
    before { allow(Throttling).to receive(:for).and_call_original }

    it "throttles each action call" do
      result

      expect(Throttling).to have_received(:for).with(:quickbooks).twice
    end
  end

  it "triggers no Nango sync and reads no Nango records" do
    result

    expect(WebMock).not_to have_requested(:post, "https://api.nango.dev/sync/trigger")
    expect(WebMock).not_to have_requested(:get, %r{https://api.nango.dev/records})
  end

  context "when the integration is a sandbox" do
    let(:sandbox) { true }
    let(:provider_config_key) { "quickbooks-sandbox" }

    it "queries with the sandbox provider config key" do
      expect(result).to be_success
      expect(tax_codes_request).to have_been_requested.once
      expect(tax_rates_request).to have_been_requested.once
    end
  end

  context "with rates that are not decimals" do
    let(:tax_codes_body) do
      records(tax_code("20", "1"), tax_code("21", "2"), tax_code("22", "3"), tax_code("23", "4"), tax_code("24", "5", "6"))
    end
    let(:tax_rates_body) do
      records(
        {"Id" => "1", "RateValue" => "abc"},
        {"Id" => "2", "RateValue" => nil},
        {"Id" => "3", "RateValue" => 100},
        {"Id" => "4", "RateValue" => "-1.25"},
        {"Id" => "5", "RateValue" => 7.5},
        {"Id" => "6"}
      )
    end

    it "stores a decimal rate as is and nil for anything else" do
      expect(result.tax_codes.map { |tax_code| [tax_code.external_id, tax_code.tax_rate] }).to eq(
        [
          ["20", nil],
          ["21", nil],
          ["22", BigDecimal("100")],
          ["23", BigDecimal("-1.25")],
          ["24", nil]
        ]
      )
    end
  end

  context "with an empty sales tax rate list" do
    let(:tax_codes_body) { records(tax_code("20").merge("SalesTaxRateList" => {"TaxRateDetail" => []})) }

    it "stores a nil rate" do
      expect(stored_tax_codes).to eq([["20", "Code 20", nil]])
    end
  end

  context "with a single sales tax rate detail that is not in a list" do
    let(:tax_codes_body) do
      records(tax_code("20").merge("SalesTaxRateList" => {"TaxRateDetail" => {"TaxRateRef" => {"value" => "3"}}}))
    end

    it "stores a nil rate" do
      expect(stored_tax_codes).to eq([["20", "Code 20", nil]])
    end
  end

  context "with a sales tax rate detail that is not an object" do
    let(:tax_codes_body) do
      records(tax_code("20").merge("SalesTaxRateList" => {"TaxRateDetail" => ["x"]}))
    end

    it "stores a nil rate" do
      expect(stored_tax_codes).to eq([["20", "Code 20", nil]])
    end
  end

  context "with duplicate ids" do
    let(:tax_codes_body) { records(tax_code("10", "1"), tax_code("10", "3").merge("Name" => "Lago Tax Again")) }

    it "stores each id once" do
      expect(stored_tax_codes).to eq([["10", "Code 10", BigDecimal("0")]])
    end
  end

  context "with no active tax code" do
    let(:tax_codes_body) { records(tax_code("10", "1", active: false)) }

    before { create(:integration_item, integration:, item_type: :tax, external_id: "1") }

    it "removes the existing tax codes and returns none" do
      expect(result).to be_success
      expect(result.tax_codes).to be_empty
      expect(integration.integration_items.tax).to be_empty
    end
  end

  context "with existing integration items" do
    let(:other_integration) { create(:quickbooks_integration, organization: create(:organization)) }
    let!(:old_tax_code) { create(:integration_item, integration:, item_type: :tax, external_id: "1") }
    let!(:standard_item) { create(:integration_item, integration:, item_type: :standard, external_id: "2") }
    let!(:account_item) { create(:integration_item, integration:, item_type: :account, external_id: "3") }
    let!(:customer_item) { create(:integration_item, integration:, item_type: :customer, external_id: "4") }
    let!(:other_tax_code) { create(:integration_item, integration: other_integration, item_type: :tax, external_id: "5") }

    it "replaces only the tax codes of the integration" do
      result

      expect(IntegrationItem.exists?(old_tax_code.id)).to be(false)
      expect(integration.integration_items.tax.pluck(:external_id)).to contain_exactly("10", "11", "12", "13", "14")
      expect(integration.integration_items.where.not(item_type: :tax))
        .to contain_exactly(standard_item, account_item, customer_item)
      expect(integration.integration_items.tax.pluck(:organization_id).uniq).to eq([organization.id])
      expect(other_tax_code.reload.external_id).to eq("5")
    end
  end

  context "with an existing tax code" do
    let!(:old_tax_code) { create(:integration_item, integration:, item_type: :tax, external_id: "1") }
    let(:tax_codes_at_lock) { [] }

    before do
      allow(integration).to receive(:lock!).and_wrap_original do |original|
        tax_codes_at_lock.concat(integration.integration_items.tax.pluck(:id))
        original.call
      end
    end

    it "locks the integration before deleting the tax codes" do
      result

      expect(integration).to have_received(:lock!).once
      expect(tax_codes_at_lock).to eq([old_tax_code.id])
      expect(IntegrationItem.exists?(old_tax_code.id)).to be(false)
    end
  end

  context "when inserting the tax codes fails" do
    let!(:old_tax_code) { create(:integration_item, integration:, item_type: :tax, external_id: "1") }

    before do
      allow(IntegrationItem).to receive(:insert_all!).and_raise(ActiveRecord::StatementInvalid, "insert failed")
    end

    it "raises and keeps the existing tax codes" do
      expect { result }.to raise_error(ActiveRecord::StatementInvalid, "insert failed")

      expect(integration.integration_items.tax.pluck(:id)).to eq([old_tax_code.id])
    end
  end

  context "when a query returns a full page" do
    let(:tax_codes_body) { records(*Array.new(1000) { |index| tax_code((100 + index).to_s, "1") }) }
    let!(:second_page_request) do
      stub_query("SELECT * FROM TaxCode STARTPOSITION 1001 MAXRESULTS 1000", records(tax_code("2000", "3")))
    end

    it "fetches the next page until one is not full" do
      expect(result).to be_success
      expect(tax_codes_request).to have_been_requested.once
      expect(second_page_request).to have_been_requested.once
      expect(result.tax_codes.size).to eq(1001)
      expect(result.tax_codes.last.tax_rate).to eq(BigDecimal("4"))
    end

    context "with the QuickBooks throttle window open" do
      before { allow(Throttling).to receive(:for).and_call_original }

      it "throttles each page, not each query" do
        result

        expect(Throttling).to have_received(:for).with(:quickbooks).exactly(3).times
      end
    end
  end

  context "when every page is full" do
    let!(:old_tax_code) { create(:integration_item, integration:, item_type: :tax, external_id: "1") }
    let(:tax_codes_request) do
      stub_request(:post, action_url)
        .with(body: hash_including(action_name: "query-entities"))
        .to_return(
          status: 200,
          body: records(*Array.new(1000) { |index| tax_code((100 + index).to_s, "1") }),
          headers: {"Content-Type" => "application/json"}
        )
    end

    it "stops at the request limit, fails and keeps the existing tax codes" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(result.error.messages).to eq(tax_codes: ["too_many_tax_codes"])
      expect(tax_codes_request).to have_been_requested.times(25)
      expect(integration.integration_items.tax.pluck(:id)).to eq([old_tax_code.id])
      expect(log_output.string)
        .to include(%(QuickBooks tax codes over the fetch limit {"integration_id":"#{integration.id}","fetched":25000}))
    end
  end

  context "when Nango returns a 429" do
    let(:tax_codes_request) do
      stub_query(tax_codes_query, {"Fault" => {"Error" => [{"code" => "3001"}], "type" => "ThrottlingFault"}}.to_json, status: 429)
    end

    it "raises NextWindowThrottlingError" do
      expect { result }.to raise_error(BaseService::NextWindowThrottlingError)
    end
  end

  context "when Nango returns the QuickBooks throttling fault in its error body" do
    let(:tax_codes_request) do
      stub_query(
        tax_codes_query,
        {"error" => {"code" => "action_script_failure", "payload" => {"message" => "message=ThrottleExceeded"}}}.to_json,
        status: 500
      )
    end

    it "raises NextWindowThrottlingError" do
      expect { result }.to raise_error(BaseService::NextWindowThrottlingError)
    end
  end

  context "when the QuickBooks throttle window is full" do
    let(:throttle) { instance_double(Throttling::Base, check: false) }

    before { allow(Throttling).to receive(:for).with(:quickbooks).and_return(throttle) }

    it "raises NextWindowThrottlingError before any request" do
      expect { result }.to raise_error(BaseService::NextWindowThrottlingError)
      expect(WebMock).not_to have_requested(:any, /nango/)
    end
  end

  context "when Nango returns a 500 on the tax codes query" do
    let(:tax_codes_request) do
      stub_query(tax_codes_query, {"error" => "fake-intuit-detail #{realm_id}"}.to_json, status: 500)
    end

    it_behaves_like "a tax codes fetch failure"
    it_behaves_like "a logged Nango failure"

    it "logs the HTTP status" do
      result

      expect(log_output.string).to include('"status":"500"')
    end
  end

  context "when Nango returns a 500 on the tax rates query" do
    let(:tax_rates_request) do
      stub_query(tax_rates_query, {"error" => "fake-intuit-detail #{realm_id}"}.to_json, status: 500)
    end

    it_behaves_like "a tax codes fetch failure"
    it_behaves_like "a logged Nango failure"
  end

  context "when Nango returns an unparsable body" do
    let(:tax_codes_body) { "<html>fake-intuit-detail</html>" }

    it_behaves_like "a tax codes fetch failure"
    it_behaves_like "a logged Nango failure"
  end

  context "when Nango returns a body without records" do
    let(:tax_codes_body) { {"fake-intuit-detail" => realm_id}.to_json }

    it_behaves_like "a tax codes fetch failure"
  end

  context "when Nango returns a body that is not an object" do
    let(:tax_codes_body) { [].to_json }

    it_behaves_like "a tax codes fetch failure"
  end

  context "when Nango returns records that are not a list" do
    let(:tax_codes_body) { {records: "x"}.to_json }

    it_behaves_like "a tax codes fetch failure"
  end
end
