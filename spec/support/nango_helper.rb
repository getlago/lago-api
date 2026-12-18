# frozen_string_literal: true

# Stubs the Nango action endpoint that the aggregator integrations (Anrok, Avalara, NetSuite...) call,
# so specs run the real HTTP client and the error handling of Integrations::Aggregator::BaseService.
#
#   stub_nango_action(status: 503, body: "")
#   stub_nango_action({status: 503, body: ""}, anrok_draft_taxes_answer) # 503, then a success
#   stub_nango_action_failing_with(Integrations::Aggregator::TaskExpiredError)
module NangoHelper
  NANGO_ACTION_ENDPOINT = "https://api.nango.dev/action/trigger"

  # A Nango answer for each error of Integrations::Aggregator::BaseService.retryable_errors.
  RETRYABLE_ERROR_ANSWERS = {
    "Integrations::Aggregator::BadGatewayError" => {status: 502, body: "502 Bad Gateway"},
    "Integrations::Aggregator::RequestLimitError" => {status: 429, body: {error: {code: "SSS_REQUEST_LIMIT_EXCEEDED"}}.to_json},
    "Integrations::Aggregator::OutOfMemoryError" => {
      status: 200,
      body: {succeededInvoices: [], failedInvoices: [{validation_errors: "function_runtime_out_of_memory"}]}.to_json
    },
    "Integrations::Aggregator::TaskInProgressError" => {
      status: 500,
      body: {error: {code: "action_script_failure", message: "Task abc12345-1234-1234-1234-abc123456789 is in progress"}}.to_json
    },
    "Integrations::Aggregator::TaskExpiredError" => {
      status: 500,
      body: {error: {code: "action_script_failure", message: "Task abc12345-1234-1234-1234-abc123456789 expired"}}.to_json
    },
    "Integrations::Aggregator::OrchestratorFailureError" => {
      status: 500,
      body: {error: {code: "action_script_failure", message: "POST http://nango-orchestrator-svc.nango/v1/immediate failed"}}.to_json
    },
    "Integrations::Aggregator::ServerContentionError" => {
      status: 200,
      body: {succeededInvoices: [], failedInvoices: [{validation_errors: "API limit exceeded"}]}.to_json
    },
    "Integrations::Aggregator::ServerError" => {status: 503, body: ""},
    "Integrations::Aggregator::TimeoutError" => Net::ReadTimeout
  }.freeze

  def nango_action_endpoint
    NANGO_ACTION_ENDPOINT
  end

  # Each response is a WebMock response hash or a lambda taking the request. Several responses are
  # returned in order, the last one repeating.
  def stub_nango_action(*responses)
    stub_request(:post, NANGO_ACTION_ENDPOINT).to_return(*responses)
  end

  # The JSON payloads of the Nango action requests sent so far, in order.
  def nango_action_payloads
    pattern = WebMock::RequestPattern.new(:post, NANGO_ACTION_ENDPOINT)

    WebMock::RequestRegistry.instance.requested_signatures.hash.keys
      .select { |request| pattern.matches?(request) }
      .map { |request| JSON.parse(request.body) }
  end

  def stub_nango_action_failing_with(error_class)
    answer = RETRYABLE_ERROR_ANSWERS.fetch(error_class.name)
    return stub_request(:post, NANGO_ACTION_ENDPOINT).to_raise(answer) if answer.is_a?(Class)

    stub_nango_action(answer)
  end

  # Stubs the Nango connection endpoints used by Integrations::Aggregator::ClaimConnectionService: the list
  # read (GET /connections, which returns tags without credentials and without refreshing the token) and the
  # tag write (PATCH /connections/:id). Every connection carries `tags`: the create services only accept one
  # tagged with their organization, {"organization_id" => organization.id}.
  def stub_nango_connections(tags: {})
    stub_request(:get, %r{\Ahttps://api\.nango\.dev/connections(\?|\z)}).to_return do |request|
      {
        status: 200,
        body: {connections: [{provider_config_key: request.headers["Provider-Config-Key"], tags:}]}.to_json,
        headers: {"Content-Type" => "application/json"}
      }
    end
    stub_request(:patch, %r{\Ahttps://api\.nango\.dev/connections/}).to_return(status: 200, body: {success: true}.to_json)
  end

  # Stubs the list read (GET /connections?connectionId=) and the tag write (PATCH /connections/:id) read and
  # written by Integrations::Aggregator::ClaimConnectionService. The connection carries `tags`: pass
  # {"organization_id" => organization.id} for a connection of the organization, {} for an untagged one.
  # Returns the PATCH stub.
  def stub_nango_connection(connection_id:, provider_config_key:, tags: {})
    stub_request(:get, "https://api.nango.dev/connections")
      .with(query: {connectionId: connection_id})
      .to_return(
        status: 200,
        body: {connections: [{connection_id:, provider_config_key:, tags:}]}.to_json,
        headers: {"Content-Type" => "application/json"}
      )

    patch_url = "https://api.nango.dev/connections/#{ERB::Util.url_encode(connection_id)}?provider_config_key=#{provider_config_key}"
    stub_request(:patch, patch_url).to_return(status: 200, body: {success: true}.to_json)
  end

  # A successful Anrok draft taxes answer that taxes each requested fee at `rate`.
  def anrok_draft_taxes_answer(rate: 0.1)
    lambda do |request|
      fees = JSON.parse(request.body).dig("input", 0, "fees").map do |fee|
        tax_amount_cents = (fee["amount_cents"].to_i * rate).round

        {
          item_key: fee["item_key"],
          item_id: fee["item_id"],
          item_code: fee["item_code"],
          amount_cents: fee["amount_cents"],
          tax_amount_cents:,
          tax_breakdown: [{name: "GST/HST", rate: rate.to_s, tax_amount: tax_amount_cents, type: "tax"}]
        }
      end

      {status: 200, body: {succeededInvoices: [{id: "inv_1", fees:}], failedInvoices: []}.to_json}
    end
  end
end
