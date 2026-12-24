# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Fonoa::Client do
  subject(:client) { described_class.new(integration:) }

  let(:integration) { build(:fonoa_integration, settings: {environment: "test", lookup_enabled: false}) }
  let(:api_key) { integration.api_key }
  let(:base_url) { "https://api-demo.fonoa.com" }
  let(:calculation_id) { "calc_1" }
  let(:calculation_url) { "#{base_url}/tax/v2/calculations/#{calculation_id}" }
  let(:payload) do
    {
      supplier: {id: "billing_entity_code", taxable: true, country: "fr"},
      customer: {taxable: false, country: "fr"},
      transaction: {
        price_includes_tax: false,
        date: "2026-12-14T00:00:00+01:00",
        description: "lago_invoice:secret_description",
        items: [{id: "1", unit_price: described_class.unit_price(4930, "EUR"), quantity: 1, tax_category_code: "fs_0504020000"}]
      }
    }
  end
  # Answer of the demo host for one French line of 49.30 at 20 %.
  let(:calculation_body) do
    <<~JSON
      {
        "data": {
          "id": "calc_1",
          "result": {
            "total_gross": 59.16,
            "total_net": 49.30,
            "total_indirect_tax_amount": 9.86,
            "total_taxes": [{"type": "indirect", "tax_type": "VAT", "amount": 9.86}],
            "items": [
              {
                "id": "1",
                "quantity": 1,
                "unit_price": 49.3,
                "net_amount": 49.3,
                "indirect_tax_amount": 9.86,
                "tax_breakdown": [{"type": "indirect", "tax_type": "VAT", "name": "TVA", "rate": 0.2, "amount": 9.86}]
              }
            ]
          }
        }
      }
    JSON
  end
  # Answer of the demo host to a GET of a committed calculation: the POST answer sits under output.
  let(:stored_calculation_body) do
    <<~JSON
      {
        "data": {
          "uuid": "calc_1",
          "external_id": null,
          "status": "commited",
          "input": {},
          "output": #{JSON.parse(calculation_body)["data"].to_json}
        }
      }
    JSON
  end
  let(:json_headers) { {"Content-Type" => "application/json"} }

  before { stub_const("LagoHttpClient::Client::RETRY_BACKOFF_RANGE", 0.0..0.0) }

  describe ".unit_price" do
    def json_price(amount_cents, currency)
      {unit_price: described_class.unit_price(amount_cents, currency)}.to_json
    end

    it "serializes the exact decimal as a JSON number, without a Float" do
      expect(described_class.unit_price(4930, "EUR")).to be_a(JSON::Fragment)
      expect(json_price(4930, "EUR")).to eq('{"unit_price":49.3}')
    end

    it "uses the subunit of the currency" do
      expect(json_price(4933, "JPY")).to eq('{"unit_price":4933.0}')
      expect(json_price(12_345, "KWD")).to eq('{"unit_price":12.345}')
    end

    it "keeps every digit of a large amount" do
      # 1 234 567 890 123 456 789 cents is past the 15 significant digits a Float keeps.
      expect(json_price(1_234_567_890_123_456_789, "EUR")).to eq('{"unit_price":12345678901234567.89}')
    end
  end

  describe "#calculate" do
    subject(:result) { client.calculate(payload) }

    let(:calculations_url) { "#{base_url}/tax/v2/calculations" }

    before do
      stub_request(:post, calculations_url).to_return(status: 200, body: calculation_body, headers: json_headers)
    end

    it "sends the payload as JSON with the API key" do
      result

      expect(WebMock).to have_requested(:post, calculations_url).with(
        body: payload.to_json,
        headers: {"Ocp-Apim-Subscription-Key" => api_key, "Content-Type" => "application/json"}
      )
    end

    it "returns the calculation with BigDecimal amounts" do
      expect(result).to be_success
      expect(result.calculation["data"]["id"]).to eq("calc_1")

      tax_amount = result.calculation["data"]["result"]["items"].first["indirect_tax_amount"]
      expect(tax_amount).to be_a(BigDecimal)
      expect(tax_amount).to eq(BigDecimal("9.86"))
      expect(result.calculation["data"]["result"]["total_net"]).to eq(BigDecimal("49.30"))
      expect(result.calculation["data"]["result"]["items"].first["tax_breakdown"].first["rate"]).to eq(BigDecimal("0.2"))
    end

    context "when building the HTTP client" do
      before { allow(LagoHttpClient::Client).to receive(:new).and_call_original }

      it "sets the timeouts and the SSL retry" do
        result

        expect(LagoHttpClient::Client).to have_received(:new)
          .with(calculations_url, open_timeout: 5, read_timeout: 30, retries_on: [OpenSSL::SSL::SSLError])
      end
    end

    context "when the integration is in production" do
      let(:integration) { build(:fonoa_integration, settings: {environment: "production", lookup_enabled: false}) }
      let(:base_url) { "https://api.fonoa.com" }

      it "calls the production host" do
        expect(result).to be_success
        expect(WebMock).to have_requested(:post, "https://api.fonoa.com/tax/v2/calculations")
      end
    end

    context "when the integration is in test" do
      it "calls the demo host" do
        expect(result).to be_success
        expect(WebMock).to have_requested(:post, "https://api-demo.fonoa.com/tax/v2/calculations")
      end
    end

    context "when the first attempt fails with an SSL error" do
      before do
        stub_request(:post, calculations_url)
          .to_raise(OpenSSL::SSL::SSLError)
          .then.to_return(status: 200, body: calculation_body, headers: json_headers)
      end

      it "retries and returns the calculation" do
        expect(result).to be_success
        expect(result.calculation["data"]["id"]).to eq("calc_1")
        expect(WebMock).to have_requested(:post, calculations_url).twice
      end
    end

    context "when Fonoa answers 404" do
      before { stub_request(:post, calculations_url).to_return(status: 404, body: "{}") }

      it "returns an unexpected error" do
        expect(result).to be_failure
        expect(result.error.error_code).to eq("unexpected_error")
        expect(result.error.error_message).to eq("Fonoa answered HTTP 404")
      end
    end

    context "when Fonoa answers 202 without a body" do
      before { stub_request(:post, calculations_url).to_return(status: 202, body: "") }

      it "returns an unexpected error" do
        expect(result).to be_failure
        expect(result.error.error_code).to eq("unexpected_error")
        expect(result.error.error_message).to eq("Fonoa answered HTTP 202 with a body that is not a JSON object")
      end
    end

    [Net::WriteTimeout, Errno::EPIPE].each do |error_class|
      context "when sending the body fails with #{error_class}" do
        before { stub_request(:post, calculations_url).to_raise(error_class) }

        it "raises a TransientError without cause" do
          expect { result }.to raise_error(Integrations::Fonoa::TransientError) do |error|
            expect(error.message).to eq("Fonoa did not answer POST /tax/v2/calculations: #{error_class.name}")
            expect(error.cause).to be_nil
          end
        end
      end
    end
  end

  describe "#commit" do
    subject(:result) { client.commit(calculation_id, timestamp:) }

    let(:commit_url) { "#{calculation_url}/commit" }
    let(:timestamp) { Time.zone.parse("2026-12-14T09:30:00.123456Z").in_time_zone("Europe/Paris") }

    before { stub_request(:post, commit_url).to_return(status: 202, body: "") }

    it "sends the timestamp in RFC 3339 with seconds and offset, without milliseconds" do
      result

      expect(WebMock).to have_requested(:post, commit_url).with(
        body: {timestamp: "2026-12-14T10:30:00+01:00"}.to_json,
        headers: {"Ocp-Apim-Subscription-Key" => api_key, "Content-Type" => "application/json"}
      )
    end

    it "returns no error and no calculation on a 202" do
      expect(result).to be_success
      expect(result.calculation).to be_nil
    end

    context "when the timestamp is in UTC" do
      let(:timestamp) { Time.utc(2026, 12, 14, 9, 30, 0) }

      it "writes the offset as +00:00" do
        result

        expect(WebMock).to have_requested(:post, commit_url).with(body: {timestamp: "2026-12-14T09:30:00+00:00"}.to_json)
      end
    end

    context "when Fonoa answers 404" do
      before { stub_request(:post, commit_url).to_return(status: 404, body: '{"message": "Not found"}') }

      it "returns calculation_not_found" do
        expect(result).to be_failure
        expect(result.error.error_code).to eq("calculation_not_found")
      end
    end

    context "when the calculation id holds characters to escape" do
      let(:calculation_id) { "calc/../1" }
      let(:commit_url) { "#{base_url}/tax/v2/calculations/calc%2F..%2F1/commit" }

      it "escapes it in the path" do
        expect(result).to be_success
        expect(WebMock).to have_requested(:post, commit_url)
      end
    end
  end

  describe "#get_calculation" do
    subject(:result) { client.get_calculation(calculation_id) }

    let(:status) { 200 }
    let(:body) { stored_calculation_body }

    before { stub_request(:get, calculation_url).to_return(status:, body:, headers: json_headers) }

    it "sends the API key and the JSON content type" do
      result

      expect(WebMock).to have_requested(:get, calculation_url)
        .with(headers: {"Ocp-Apim-Subscription-Key" => api_key, "Content-Type" => "application/json"})
    end

    it "returns the calculation with BigDecimal amounts" do
      expect(result).to be_success
      expect(result.calculation["data"]["status"]).to eq("commited")
      expect(result.calculation["data"]["output"]["result"]["total_indirect_tax_amount"]).to eq(BigDecimal("9.86"))
      expect(result.calculation["data"]["output"]["result"]["total_indirect_tax_amount"]).to be_a(BigDecimal)
    end

    context "when the success body is not JSON" do
      let(:body) { "<html>maintenance</html>" }

      it "returns an unexpected error" do
        expect(result).to be_failure
        expect(result.error.error_code).to eq("unexpected_error")
        expect(result.error.error_message).to eq("Fonoa answered HTTP 200 with a body that is not a JSON object")
      end
    end

    context "when the success body is empty" do
      let(:body) { "" }

      it "returns an unexpected error" do
        expect(result).to be_failure
        expect(result.error.error_code).to eq("unexpected_error")
        expect(result.error.error_message).to eq("Fonoa answered HTTP 200 with a body that is not a JSON object")
      end
    end

    context "when the calculation id is blank" do
      let(:calculation_id) { "" }

      it "raises an ArgumentError without calling Fonoa" do
        expect { result }.to raise_error(ArgumentError, "calculation_id is blank")
        expect(WebMock).not_to have_requested(:get, /fonoa/)
      end
    end

    context "when the success body is JSON but not an object" do
      let(:body) { "[]" }

      it "returns an unexpected error" do
        expect(result).to be_failure
        expect(result.error.error_code).to eq("unexpected_error")
      end
    end

    context "when Fonoa answers 400" do
      let(:status) { 400 }

      context "with a list of field errors" do
        let(:body) do
          '{"errors": [{"code": "001", "field": "customer_zip_code", "message": "Missing parameter"},' \
            '{"field": "Transaction.items", "message": "too many line items"}]}'
        end

        it "returns a validation error with each field and message" do
          expect(result).to be_failure
          expect(result.error).to be_a(BaseService::ThirdPartyFailure)
          expect(result.error.third_party).to eq("Fonoa")
          expect(result.error.error_code).to eq("validation")
          expect(result.error.error_message).to eq("customer_zip_code: Missing parameter; Transaction.items: too many line items")
        end
      end

      context "with the demo host answer to too many line items" do
        let(:body) do
          '{"errors":[{"message":"Your calculation request contains too many line items. ' \
            'Please contact support if you believe this limit should be increased",' \
            '"field":"Transaction.items","type":"validation"}]}'
        end

        it "returns the field and the message" do
          expect(result.error.error_code).to eq("validation")
          expect(result.error.error_message).to eq(
            "Transaction.items: Your calculation request contains too many line items. " \
            "Please contact support if you believe this limit should be increased"
          )
        end
      end

      context "with the demo host answer to a US customer without zip code" do
        let(:body) do
          '{"errors":[{"message":"Error: customer_zip_code: Missing parameter | ' \
            "Label: lookup if customer zip is an army base | " \
            'Code: [usDigitalServiceLogic-usDigitalServiceLogic:26]","code":"001","type":"validation"}]}'
        end

        it "returns the code and the message" do
          expect(result.error.error_code).to eq("validation")
          expect(result.error.error_message).to eq(
            "001: Error: customer_zip_code: Missing parameter | Label: lookup if customer zip is an army base | " \
            "Code: [usDigitalServiceLogic-usDigitalServiceLogic:26]"
          )
        end
      end

      context "with an error without field" do
        let(:body) { '{"errors": [{"code": "001", "message": "Missing parameter"}]}' }

        it "uses the error code as the field" do
          expect(result.error.error_code).to eq("validation")
          expect(result.error.error_message).to eq("001: Missing parameter")
        end
      end

      context "with a top-level message" do
        let(:body) { '{"message": "Invalid request"}' }

        it "uses the message" do
          expect(result.error.error_code).to eq("validation")
          expect(result.error.error_message).to eq("Invalid request")
        end
      end

      context "with errors that are not objects" do
        let(:body) { '{"errors": ["bad"], "message": "Invalid request"}' }

        it "uses the top-level message" do
          expect(result.error.error_code).to eq("validation")
          expect(result.error.error_message).to eq("Invalid request")
        end
      end

      context "with errors that hold no field, code or message" do
        let(:body) { '{"errors": [{"type": "validation"}], "message": "Invalid request"}' }

        it "uses the top-level message" do
          expect(result.error.error_code).to eq("validation")
          expect(result.error.error_message).to eq("Invalid request")
        end
      end

      context "with errors that hold no text and no top-level message" do
        let(:body) { '{"errors": [{"type": "validation"}]}' }

        it "falls back to the status" do
          expect(result.error.error_code).to eq("validation")
          expect(result.error.error_message).to eq("Fonoa answered HTTP 400")
        end
      end

      context "with a body that is not JSON" do
        let(:body) { "Bad Request" }

        it "falls back to the status" do
          expect(result.error.error_code).to eq("validation")
          expect(result.error.error_message).to eq("Fonoa answered HTTP 400")
        end
      end
    end

    [401, 403].each do |refused_status|
      context "when Fonoa answers #{refused_status}" do
        let(:status) { refused_status }
        let(:body) { '{"statusCode": 401, "message": "Access denied due to invalid subscription key."}' }

        it "returns invalid_api_key without retrying" do
          expect(result).to be_failure
          expect(result.error.error_code).to eq("invalid_api_key")
          expect(result.error.error_message).to eq("Fonoa refused the API key")
          expect(WebMock).to have_requested(:get, calculation_url).once
        end
      end
    end

    context "when Fonoa answers 404" do
      let(:status) { 404 }
      let(:body) { "" }

      it "returns calculation_not_found" do
        expect(result).to be_failure
        expect(result.error.error_code).to eq("calculation_not_found")
        expect(result.error.error_message).to eq("Fonoa has no calculation with this id")
      end
    end

    [420, 429].each do |throttled_status|
      context "when Fonoa answers #{throttled_status}" do
        let(:status) { throttled_status }
        let(:body) { "" }

        it "raises a ThrottlingError" do
          expect { result }.to raise_error(BaseService::ThrottlingError) do |error|
            expect(error.provider_name).to eq("fonoa")
            expect(error.cause).to be_nil
          end
        end
      end
    end

    [408, 409, 423, 500, 502, 503, 504, 599].each do |transient_status|
      context "when Fonoa answers #{transient_status}" do
        let(:status) { transient_status }
        let(:body) { "upstream error" }

        it "raises a TransientError" do
          expect { result }.to raise_error(Integrations::Fonoa::TransientError) do |error|
            expect(error.http_status).to eq(transient_status)
            expect(error.cause).to be_nil
            expect(error.message).to eq("Fonoa answered HTTP #{transient_status} on GET /tax/v2/calculations/calc_1")
          end
        end
      end
    end

    [405, 410, 422].each do |other_status|
      context "when Fonoa answers #{other_status}" do
        let(:status) { other_status }

        it "returns an unexpected error" do
          expect(result).to be_failure
          expect(result.error.error_code).to eq("unexpected_error")
          expect(result.error.error_message).to eq("Fonoa answered HTTP #{other_status}")
        end
      end
    end

    [Net::OpenTimeout, Net::ReadTimeout, Errno::ECONNREFUSED, Errno::ECONNRESET, SocketError].each do |error_class|
      context "when the request fails with #{error_class}" do
        before { stub_request(:get, calculation_url).to_raise(error_class) }

        it "raises a TransientError" do
          expect { result }.to raise_error(Integrations::Fonoa::TransientError) do |error|
            expect(error.http_status).to be_nil
            expect(error.cause).to be_nil
            expect(error.message).to eq("Fonoa did not answer GET /tax/v2/calculations/calc_1: #{error_class.name}")
          end
        end
      end
    end

    context "when SSL errors outlast the retries" do
      before { stub_request(:get, calculation_url).to_raise(OpenSSL::SSL::SSLError) }

      it "raises a TransientError after three attempts" do
        expect { result }.to raise_error(Integrations::Fonoa::TransientError)
        expect(WebMock).to have_requested(:get, calculation_url).times(3)
      end
    end
  end

  describe "throttling" do
    let(:calculations_url) { "#{base_url}/tax/v2/calculations" }
    let(:other_integration) { build(:fonoa_integration, settings: {environment: "test", lookup_enabled: false}) }

    # The test cache stores nothing, so the counts need a real store.
    before do
      allow(Throttling).to receive(:storage).and_return(ActiveSupport::Cache::MemoryStore.new)
      stub_request(:post, calculations_url).to_return(status: 200, body: calculation_body, headers: json_headers)
      stub_request(:get, calculation_url).to_return(status: 200, body: stored_calculation_body, headers: json_headers)
    end

    it "refuses the 26th call within one second on the demo host without sending it" do
      freeze_time do
        25.times { expect(client.calculate(payload)).to be_success }

        expect { client.get_calculation(calculation_id) }.to raise_error(BaseService::ThrottlingError) do |error|
          expect(error.provider_name).to eq("fonoa")
        end
      end

      expect(WebMock).to have_requested(:post, calculations_url).times(25)
      expect(WebMock).not_to have_requested(:get, calculation_url)
    end

    context "with a production integration" do
      let(:integration) { build(:fonoa_integration, settings: {environment: "production", lookup_enabled: false}) }
      let(:base_url) { "https://api.fonoa.com" }

      it "refuses the 51st call within one second" do
        freeze_time do
          50.times { expect(client.calculate(payload)).to be_success }

          expect { client.calculate(payload) }.to raise_error(BaseService::ThrottlingError)
        end

        expect(WebMock).to have_requested(:post, calculations_url).times(50)
      end
    end

    context "with a production integration of a sandbox organization" do
      let(:organization) { build(:organization) }
      let(:integration) { build(:fonoa_integration, organization:, settings: {environment: "production", lookup_enabled: false}) }

      before { allow(organization).to receive(:sandbox?).and_return(true) }

      it "uses the demo host limit" do
        freeze_time do
          25.times { client.calculate(payload) }

          expect { client.calculate(payload) }.to raise_error(BaseService::ThrottlingError)
        end
      end
    end

    it "accepts calls again in the next second" do
      travel_to(Time.zone.parse("2026-12-24T10:00:00Z")) do
        25.times { client.calculate(payload) }
      end

      travel_to(Time.zone.parse("2026-12-24T10:00:01Z")) do
        expect(client.calculate(payload)).to be_success
      end

      expect(WebMock).to have_requested(:post, calculations_url).times(26)
    end

    it "counts each API key on its own" do
      freeze_time do
        25.times { client.calculate(payload) }

        expect(described_class.new(integration: other_integration).calculate(payload)).to be_success
        expect { client.calculate(payload) }.to raise_error(BaseService::ThrottlingError)
      end
    end

    it "keys the count on a digest of the API key" do
      throttle = Throttling.for(:fonoa_test)
      allow(throttle).to receive(:check).and_call_original

      client.calculate(payload)

      expect(throttle).to have_received(:check).with(:client, Digest::SHA2.hexdigest(api_key))
    end
  end

  describe "Sentry tags" do
    let(:integration) { create(:fonoa_integration, settings: {environment: "test", lookup_enabled: false}) }
    let(:calculations_url) { "#{base_url}/tax/v2/calculations" }

    before { allow(Sentry).to receive(:set_tags) }

    it "tags a calculation with its endpoint and the integration, and nothing else" do
      stub_request(:post, calculations_url).to_return(status: 503, body: "")

      expect { client.calculate(payload) }.to raise_error(Integrations::Fonoa::TransientError)
      expect(Sentry).to have_received(:set_tags)
        .with(fonoa_endpoint: "POST /tax/v2/calculations", integration_id: integration.id)
    end

    it "tags a commit and a read with the path without the calculation id" do
      stub_request(:post, "#{calculation_url}/commit").to_return(status: 202, body: "")
      stub_request(:get, calculation_url).to_return(status: 200, body: stored_calculation_body, headers: json_headers)

      client.commit(calculation_id, timestamp: Time.current)
      client.get_calculation(calculation_id)

      expect(Sentry).to have_received(:set_tags)
        .with(fonoa_endpoint: "POST /tax/v2/calculations/{id}/commit", integration_id: integration.id)
      expect(Sentry).to have_received(:set_tags)
        .with(fonoa_endpoint: "GET /tax/v2/calculations/{id}", integration_id: integration.id)
    end

    it "tags a call refused by the throttle" do
      allow(Throttling).to receive(:for).with(:fonoa_test).and_return(instance_double(Throttling::Base, check: false))

      expect { client.calculate(payload) }.to raise_error(BaseService::ThrottlingError)
      expect(Sentry).to have_received(:set_tags)
        .with(fonoa_endpoint: "POST /tax/v2/calculations", integration_id: integration.id)
    end
  end

  describe "logging" do
    let(:log) { StringIO.new }
    let(:calculations_url) { "#{base_url}/tax/v2/calculations" }
    let(:messages) { [] }

    around do |example|
      logger = Rails.logger
      Rails.logger = ActiveSupport::Logger.new(log)
      example.run
    ensure
      Rails.logger = logger
    end

    def record
      outcome = yield
      messages << outcome.error&.message << outcome.error.try(:error_message)
    rescue => e
      messages << e.message << e.cause&.message
    end

    before do
      stub_request(:post, calculations_url).to_return(
        {status: 200, body: calculation_body},
        {status: 400, body: '{"errors": [{"field": "items", "message": "invalid"}]}'},
        {status: 401, body: '{"message": "Access denied"}'},
        {status: 429, body: ""},
        {status: 503, body: ""}
      )
      stub_request(:get, calculation_url).to_raise(Net::ReadTimeout)
    end

    it "never writes the API key or the request body to the logs or the errors" do
      5.times { record { client.calculate(payload) } }
      record { client.get_calculation(calculation_id) }

      written = log.string + messages.compact.join("\n")
      expect(written).not_to include(api_key)
      expect(written).not_to include("secret_description")
      expect(written).not_to include("fs_0504020000")
    end
  end
end
