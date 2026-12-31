# frozen_string_literal: true

require "rails_helper"

RSpec.describe Auth::SsoProviderKeys, cache: :memory do
  include SsoIdTokenHelper

  subject(:provider_keys) { described_class.new(integration) }

  let(:integration) { build_stubbed(:okta_integration) }
  let(:discovery_url) { "https://idp.example.com/tenant/.well-known/openid-configuration?appid=client-id" }
  let(:keys_url) { "https://idp.example.com/tenant/keys?appid=client-id" }
  let(:discovery_document) { {"issuer" => "https://idp.example.com/tenant", "jwks_uri" => keys_url} }
  let(:signing_key) { {"kid" => "key-1", "kty" => "RSA", "n" => encoded_number(2048), "e" => "AQAB", "use" => "sig"} }
  let(:rotated_key) { {"kid" => "key-2", "kty" => "RSA", "n" => encoded_number(2048, offset: 2), "e" => "AQAB", "use" => "sig"} }

  before { allow(Rails.logger).to receive(:warn) }

  def failure_log(endpoint, status: nil, provider_error_code: nil, error_class: nil)
    sso_event_log("sso_provider_request_failed", integration, endpoint:, status:, provider_error_code:, error_class:)
  end

  def stub_document(url, document)
    stub_request(:get, url).to_return(status: 200, body: document.to_json)
  end

  # A number of exactly this many bits, as a JWK holds it.
  def encoded_number(bits, offset: 1)
    Base64.urlsafe_encode64(OpenSSL::BN.new(((1 << (bits - 1)) + offset).to_s).to_s(2), padding: false)
  end

  def elapsed_time
    started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at
  end

  it "limits all the requests of a callback to 2 seconds" do
    expect(described_class::REQUESTS_TIME_LIMIT).to eq(2)
  end

  describe "#discovery" do
    it "requests the url with its query and returns only the issuer and the jwks_uri" do
      request = stub_document(discovery_url, discovery_document.merge("token_endpoint" => "https://idp.example.com/token"))

      expect(provider_keys.discovery(discovery_url)).to eq(discovery_document)
      expect(request).to have_been_requested.once
      expect(Rails.logger).not_to have_received(:warn)
    end

    it "requests a url without a query" do
      request = stub_document("https://idp.example.com/discovery", discovery_document)

      expect(provider_keys.discovery("https://idp.example.com/discovery")).to eq(discovery_document)
      expect(request).to have_been_requested.once
    end

    it "caches the document for 1 hour, for every instance" do
      request = stub_document(discovery_url, discovery_document)

      freeze_time do
        cached_at = Time.current
        2.times { expect(described_class.new(integration).discovery(discovery_url)).to eq(discovery_document) }
        expect(request).to have_been_requested.once

        travel_to(cached_at + 1.hour - 1.second)
        expect(described_class.new(integration).discovery(discovery_url)).to eq(discovery_document)
        expect(request).to have_been_requested.once

        travel_to(cached_at + 1.hour + 1.second)
        expect(described_class.new(integration).discovery(discovery_url)).to eq(discovery_document)
        expect(request).to have_been_requested.twice
      end
    end

    context "with two urls" do
      let(:other_url) { discovery_url.sub("client-id", "other-id") }
      let(:other_document) { discovery_document.merge("issuer" => "https://idp.example.com/other") }

      it "caches each one apart" do
        stub_document(discovery_url, discovery_document)
        stub_document(other_url, other_document)

        expect(provider_keys.discovery(discovery_url)).to eq(discovery_document)
        expect(provider_keys.discovery(other_url)).to eq(other_document)
      end
    end

    {
      "no issuer" => {"issuer" => nil},
      "a blank issuer" => {"issuer" => " "},
      "an issuer that is not a string" => {"issuer" => ["https://idp.example.com"]},
      "no jwks_uri" => {"jwks_uri" => nil},
      "a blank jwks_uri" => {"jwks_uri" => ""},
      "a jwks_uri that is not a string" => {"jwks_uri" => 42},
      "a jwks_uri that is not a url" => {"jwks_uri" => "https://idp example.com/keys"},
      "a jwks_uri with an invalid component" => {"jwks_uri" => "mailto:a"},
      "a jwks_uri with an invalid query" => {"jwks_uri" => "https://idp.example.com/keys?appid=%zz"}
    }.each do |description, fields|
      it "refuses a document with #{description}" do
        request = stub_document(discovery_url, discovery_document.merge(fields))

        2.times { expect(described_class.new(integration).discovery(discovery_url)).to be_nil }

        expect(request).to have_been_requested.twice
        expect(Rails.logger).to have_received(:warn).twice
          .with(failure_log("discovery", error_class: "JSON::ParserError"))
      end
    end

    {
      "http" => "http://idp.example.com/keys",
      "user information" => "https://user:password@idp.example.com/keys",
      "no host" => "https:///keys",
      "no path" => "https://idp.example.com"
    }.each do |description, jwks_uri|
      it "refuses a jwks_uri with #{description}" do
        request = stub_document(discovery_url, discovery_document.merge("jwks_uri" => jwks_uri))

        2.times { expect(described_class.new(integration).discovery(discovery_url)).to be_nil }

        expect(request).to have_been_requested.twice
        expect(Rails.logger).to have_received(:warn).twice
          .with(failure_log("discovery", error_class: "LagoHttpClient::BlockedAddressError"))
      end
    end
  end

  describe "#signing_keys" do
    context "with several keys and other fields" do
      let(:document) do
        {"keys" => [signing_key.merge("issuer" => "https://idp.example.com", "x5c" => ["certificate"]), rotated_key]}
      end

      it "requests the url with its query and returns the fields of the keys with this kid" do
        request = stub_document(keys_url, document)

        expect(provider_keys.signing_keys(keys_url, kid: "key-1"))
          .to eq([signing_key.merge("issuer" => "https://idp.example.com")])
        expect(request).to have_been_requested.once
        expect(Rails.logger).not_to have_received(:warn)
      end
    end

    it "accepts a key without a use" do
      stub_document(keys_url, {"keys" => [signing_key.except("use")]})

      expect(provider_keys.signing_keys(keys_url, kid: "key-1")).to eq([signing_key.except("use")])
    end

    it "caches the keys for 24 hours, for every instance" do
      request = stub_document(keys_url, {"keys" => [signing_key]})

      freeze_time do
        cached_at = Time.current
        2.times { expect(described_class.new(integration).signing_keys(keys_url, kid: "key-1")).to eq([signing_key]) }
        expect(request).to have_been_requested.once

        travel_to(cached_at + 24.hours - 1.second)
        expect(described_class.new(integration).signing_keys(keys_url, kid: "key-1")).to eq([signing_key])
        expect(request).to have_been_requested.once

        travel_to(cached_at + 24.hours + 1.second)
        expect(described_class.new(integration).signing_keys(keys_url, kid: "key-1")).to eq([signing_key])
        expect(request).to have_been_requested.twice
      end
    end

    context "with two urls" do
      let(:other_url) { keys_url.sub("client-id", "other-id") }
      let(:other_key) { signing_key.merge("n" => encoded_number(2048, offset: 3)) }

      it "caches each one apart" do
        stub_document(keys_url, {"keys" => [signing_key]})
        stub_document(other_url, {"keys" => [other_key]})

        expect(provider_keys.signing_keys(keys_url, kid: "key-1")).to eq([signing_key])
        expect(provider_keys.signing_keys(other_url, kid: "key-1")).to eq([other_key])
      end
    end

    it "requests the keys once when they were not cached and the kid is unknown" do
      request = stub_document(keys_url, {"keys" => [signing_key]})

      expect(provider_keys.signing_keys(keys_url, kid: "unknown")).to eq([])
      expect(request).to have_been_requested.once
    end

    {
      "an entry that is not an object" => "key-1",
      "a key without a kid" => {"kid" => nil},
      "a key without a modulus" => {"n" => nil},
      "a key without an exponent" => {"e" => nil},
      "a key with a kid that is not a string" => {"kid" => 1},
      "a key of another type" => {"kty" => "EC"},
      "an encryption key" => {"use" => "enc"},
      "a key with a modulus that is not valid base64url" => {"n" => "a"},
      "a key with an exponent that is not valid base64url" => {"e" => "a"},
      "a key with an empty exponent" => {"e" => ""}
    }.each do |description, entry|
      context "with #{description}" do
        let(:unusable_key) { entry.is_a?(Hash) ? rotated_key.merge(entry) : entry }

        it "ignores it, and refuses a document that has nothing else" do
          request = stub_request(:get, keys_url).to_return(
            {status: 200, body: {"keys" => [unusable_key]}.to_json},
            {status: 200, body: {"keys" => [unusable_key, signing_key]}.to_json}
          )

          expect(provider_keys.signing_keys(keys_url, kid: "key-1")).to be_nil
          expect(Rails.logger).to have_received(:warn).once.with(failure_log("keys", error_class: "JSON::ParserError"))

          expect(provider_keys.signing_keys(keys_url, kid: "key-1")).to eq([signing_key])
          expect(provider_keys.signing_keys(keys_url, kid: unusable_key["kid"])).to eq([])
          expect(request).to have_been_requested.times(3)
        end
      end
    end

    [["n", 2048], ["n", 4096], ["e", 32]].each do |field, bits|
      context "with #{bits} bits in #{field}" do
        let(:key) { signing_key.merge(field => encoded_number(bits)) }

        it "accepts the key" do
          stub_document(keys_url, {"keys" => [key]})

          expect(provider_keys.signing_keys(keys_url, kid: "key-1")).to eq([key])
        end
      end
    end

    [["n", 2047], ["n", 4097], ["e", 33]].each do |field, bits|
      it "ignores a key with #{bits} bits in #{field}" do
        stub_document(keys_url, {"keys" => [signing_key.merge(field => encoded_number(bits)), rotated_key]})

        expect(provider_keys.signing_keys(keys_url, kid: "key-1")).to eq([])
        expect(provider_keys.signing_keys(keys_url, kid: "key-2")).to eq([rotated_key])
      end
    end

    context "with 100 keys" do
      let(:other_keys) { Array.new(99) { |index| rotated_key.merge("kid" => "other-#{index}") } }

      it "accepts the document" do
        stub_document(keys_url, {"keys" => [*other_keys, signing_key]})

        expect(provider_keys.signing_keys(keys_url, kid: "key-1")).to eq([signing_key])
      end
    end

    context "with more than 100 keys, unusable ones included" do
      let(:unusable_keys) { Array.new(100) { |index| rotated_key.merge("kid" => "other-#{index}", "kty" => "EC") } }

      it "refuses the document and does not cache it" do
        request = stub_document(keys_url, {"keys" => [signing_key, *unusable_keys]})

        2.times { expect(described_class.new(integration).signing_keys(keys_url, kid: "key-1")).to be_nil }

        expect(request).to have_been_requested.twice
        expect(Rails.logger).to have_received(:warn).twice.with(failure_log("keys", error_class: "JSON::ParserError"))
      end
    end

    context "with more than 10 keys for one kid" do
      let(:same_kid_keys) { Array.new(11) { |index| signing_key.merge("n" => encoded_number(2048, offset: index)) } }

      it "keeps and caches the first 10 keys of each kid" do
        request = stub_document(keys_url, {"keys" => [*same_kid_keys, rotated_key]})

        2.times do
          expect(described_class.new(integration).signing_keys(keys_url, kid: "key-1")).to eq(same_kid_keys.first(10))
        end
        expect(provider_keys.signing_keys(keys_url, kid: "key-2")).to eq([rotated_key])
        expect(request).to have_been_requested.once
      end
    end

    [{}, {"keys" => nil}, {"keys" => {"kid" => "key-1"}}, {"keys" => []}].each do |document|
      it "refuses the document #{document.to_json}" do
        stub_document(keys_url, document)

        expect(provider_keys.signing_keys(keys_url, kid: "key-1")).to be_nil
        expect(Rails.logger).to have_received(:warn).once.with(failure_log("keys", error_class: "JSON::ParserError"))
      end
    end

    context "when the kid is not one of the cached keys" do
      before do
        stub_document(keys_url, {"keys" => [signing_key]})
        described_class.new(integration).signing_keys(keys_url, kid: "key-1")
        WebMock.reset_executed_requests!
      end

      it "requests the keys again and replaces the cached ones" do
        request = stub_document(keys_url, {"keys" => [rotated_key]})

        2.times { expect(described_class.new(integration).signing_keys(keys_url, kid: "key-2")).to eq([rotated_key]) }
        expect(described_class.new(integration).signing_keys(keys_url, kid: "key-1")).to eq([])
        expect(request).to have_been_requested.once
      end

      it "requests the keys again at most once a minute" do
        request = stub_document(keys_url, {"keys" => [signing_key]})

        freeze_time do
          refetched_at = Time.current
          2.times { expect(described_class.new(integration).signing_keys(keys_url, kid: "unknown")).to eq([]) }
          expect(request).to have_been_requested.once

          travel_to(refetched_at + 59.seconds)
          expect(described_class.new(integration).signing_keys(keys_url, kid: "unknown")).to eq([])
          expect(request).to have_been_requested.once

          travel_to(refetched_at + 1.minute + 1.second)
          expect(described_class.new(integration).signing_keys(keys_url, kid: "unknown")).to eq([])
          expect(request).to have_been_requested.twice
        end
      end

      context "with two urls" do
        let(:other_url) { keys_url.sub("client-id", "other-id") }

        it "limits the new requests of each url apart" do
          request = stub_document(keys_url, {"keys" => [signing_key]})
          other_request = stub_document(other_url, {"keys" => [signing_key]})

          freeze_time do
            described_class.new(integration).signing_keys(other_url, kid: "key-1")
            WebMock.reset_executed_requests!

            [keys_url, other_url].each do |url|
              2.times { expect(described_class.new(integration).signing_keys(url, kid: "unknown")).to eq([]) }
            end

            expect(request).to have_been_requested.once
            expect(other_request).to have_been_requested.once
          end
        end
      end

      it "lets a login that arrives during a refetch make its own request" do
        concurrent_result = nil
        calls = 0
        request = stub_request(:get, keys_url).to_return do
          calls += 1
          concurrent_result = described_class.new(integration).signing_keys(keys_url, kid: "key-2") if calls == 1
          {body: {"keys" => [rotated_key]}.to_json}
        end

        expect(described_class.new(integration).signing_keys(keys_url, kid: "key-2")).to eq([rotated_key])
        expect(concurrent_result).to eq([rotated_key])
        expect(request).to have_been_requested.twice
      end

      it "keeps the cached keys when the new request fails" do
        stub_request(:get, keys_url).to_return(status: 503)

        expect(provider_keys.signing_keys(keys_url, kid: "key-2")).to be_nil
        expect(Rails.logger).to have_received(:warn).once.with(failure_log("keys", status: "503"))
        expect(provider_keys.signing_keys(keys_url, kid: "key-1")).to eq([signing_key])
      end

      context "when the new request fails once" do
        let(:request) do
          stub_request(:get, keys_url).to_return(
            {status: 503},
            {status: 200, body: {"keys" => [rotated_key]}.to_json}
          )
        end

        before { request }

        it "gets the rotated key for the next instance within the same minute" do
          freeze_time do
            expect(described_class.new(integration).signing_keys(keys_url, kid: "key-2")).to be_nil
            expect(described_class.new(integration).signing_keys(keys_url, kid: "key-2")).to eq([rotated_key])
          end

          expect(request).to have_been_requested.twice
          expect(Rails.logger).to have_received(:warn).once.with(failure_log("keys", status: "503"))
        end
      end

      context "when the new request fails twice" do
        let(:request) { stub_request(:get, keys_url).to_return(status: 503) }

        before { request }

        it "returns nil and logs each failure within the same minute" do
          freeze_time do
            2.times { expect(described_class.new(integration).signing_keys(keys_url, kid: "key-2")).to be_nil }
          end

          expect(request).to have_been_requested.twice
          expect(Rails.logger).to have_received(:warn).twice.with(failure_log("keys", status: "503"))
        end
      end
    end
  end

  {
    "discovery" => ->(provider_keys, url) { provider_keys.discovery(url) },
    "keys" => ->(provider_keys, url) { provider_keys.signing_keys(url, kid: "key-1") }
  }.each do |endpoint, call|
    describe "a failed #{endpoint} request" do
      let(:url) { (endpoint == "discovery") ? discovery_url : keys_url }
      let(:valid_document) { (endpoint == "discovery") ? discovery_document : {"keys" => [signing_key]} }
      let(:valid_result) { (endpoint == "discovery") ? discovery_document : [signing_key] }

      {
        "an HTTP error" => [
          ->(request) { request.to_return(status: 401, body: {error: "invalid_client"}.to_json) },
          {status: "401", provider_error_code: "invalid_client"}
        ],
        "a timeout" => [->(request) { request.to_raise(Net::OpenTimeout) }, {error_class: "Net::OpenTimeout"}],
        "a DNS error" => [->(request) { request.to_raise(SocketError) }, {error_class: "SocketError"}],
        "a TLS error" => [->(request) { request.to_raise(OpenSSL::SSL::SSLError) }, {error_class: "OpenSSL::SSL::SSLError"}],
        "invalid JSON" => [->(request) { request.to_return(body: "<html>") }, {error_class: "JSON::ParserError"}],
        "a JSON array" => [->(request) { request.to_return(body: "[]") }, {error_class: "JSON::ParserError"}],
        "an empty body" => [->(request) { request.to_return(body: "") }, {error_class: "JSON::ParserError"}]
      }.each do |description, (fail_request, logged_fields)|
        it "returns nil, logs one warning and caches nothing with #{description}" do
          request = stub_request(:get, url)
          fail_request.call(request)

          expect(call.call(provider_keys, url)).to be_nil
          expect(request).to have_been_requested.once
          expect(Rails.logger).to have_received(:warn).once.with(failure_log(endpoint, **logged_fields))

          stub_document(url, valid_document)
          expect(call.call(provider_keys, url)).to eq(valid_result)
        end
      end

      context "when the document is over 512 KB" do
        let(:request) { stub_document(url, valid_document.merge("padding" => "a" * 512.kilobytes)) }

        before { request }

        it "returns nil, logs one warning and caches nothing" do
          expect(call.call(provider_keys, url)).to be_nil
          expect(request).to have_been_requested.once
          expect(Rails.logger).to have_received(:warn).once
            .with(failure_log(endpoint, error_class: "LagoHttpClient::ResponseTooLargeError"))

          stub_document(url, valid_document)
          expect(call.call(provider_keys, url)).to eq(valid_result)
        end
      end

      it "refuses an http url without requesting it" do
        expect(call.call(provider_keys, url.sub("https", "http"))).to be_nil
        expect(a_request(:any, /idp/)).not_to have_been_made
        expect(Rails.logger).to have_received(:warn).once
          .with(failure_log(endpoint, error_class: "LagoHttpClient::BlockedAddressError"))
      end

      it "refuses a string that is not a url" do
        expect(call.call(provider_keys, "https://idp example.com/")).to be_nil
        expect(Rails.logger).to have_received(:warn).once.with(failure_log(endpoint, error_class: "JSON::ParserError"))
      end

      context "when private addresses are blocked" do
        before { ENV["LAGO_WEBHOOK_ALLOW_PRIVATE_URLS"] = "false" }

        it "refuses a private address without requesting it" do
          expect(call.call(provider_keys, "https://127.0.0.1/document")).to be_nil
          expect(a_request(:any, /127/)).not_to have_been_made
          expect(Rails.logger).to have_received(:warn).once
            .with(failure_log(endpoint, error_class: "LagoHttpClient::BlockedAddressError"))
        end
      end

      context "when the provider answers" do
        before do
          stub_document(url, valid_document)
          allow(LagoHttpClient::Client).to receive(:new).and_call_original
        end

        it "sends the request once, with short timeouts and private addresses blocked" do
          call.call(provider_keys, url)

          expect(LagoHttpClient::Client).to have_received(:new).once.with(
            url,
            open_timeout: 1,
            read_timeout: 1,
            write_timeout: 1,
            max_retries: 0,
            max_response_bytes: 512.kilobytes,
            block_private_addresses: true
          )
        end
      end
    end
  end

  describe "the time limit" do
    context "when the server never finishes" do
      let(:server) { TCPServer.new("127.0.0.1", 0) }
      let(:server_port) { server.addr[1] }
      let(:connection_ends) { Queue.new }
      let(:server_thread) do
        Thread.new do
          connection = server.accept
          serve(connection)
        rescue EOFError, Errno::ECONNRESET, Errno::EPIPE
          connection_ends << :closed_by_client
        end
      end

      before do
        stub_const("#{described_class}::REQUESTS_TIME_LIMIT", 0.2)
        WebMock.disable_net_connect!(allow_localhost: true)
        server_thread
        # A collected socket is closed too: only an explicit close must count.
        GC.disable
      end

      after do
        GC.enable
        WebMock.disable_net_connect!
        server_thread.kill
        server_thread.join
        server.close
      end

      context "when the answer comes a few bytes at a time" do
        before do
          allow(LagoHttpClient::Client).to receive(:new).and_wrap_original do |original, _url, **options|
            original.call("http://127.0.0.1:#{server_port}/slow", **options)
          end
        end

        def serve(connection)
          connection.readpartial(4096)
          connection.write("HTTP/1.1 200 OK\r\nContent-Length: 100000\r\n\r\n")
          loop do
            connection.write("  ")
            connection.read_nonblock(1) if connection.wait_readable(0.02)
          end
        end

        it "abandons the request, logs it and closes its connection" do
          duration = elapsed_time { expect(provider_keys.signing_keys(keys_url, kid: "key-1")).to be_nil }

          expect(duration).to be_between(0.2, 10)
          expect(Rails.logger).to have_received(:warn).once.with(failure_log("keys", error_class: "Timeout::Error"))
          expect(connection_ends.pop(timeout: 1)).to eq(:closed_by_client)
        end
      end

      context "when the TLS handshake gets no answer" do
        def serve(connection)
          loop { connection.readpartial(4096) }
        end

        it "abandons the request, logs it and closes its connection" do
          duration = elapsed_time do
            expect(provider_keys.signing_keys("https://127.0.0.1:#{server_port}/keys", kid: "key-1")).to be_nil
          end

          expect(duration).to be_between(0.2, 10)
          expect(Rails.logger).to have_received(:warn).once.with(failure_log("keys", error_class: "Timeout::Error"))
          expect(connection_ends.pop(timeout: 1)).to eq(:closed_by_client)
        end
      end
    end

    context "when the DNS resolution is slow" do
      let(:keys_request) { stub_document(keys_url, {"keys" => [signing_key]}) }

      before do
        ENV["LAGO_WEBHOOK_ALLOW_PRIVATE_URLS"] = "false"
        stub_const("#{described_class}::REQUESTS_TIME_LIMIT", 0.2)
        allow(Addrinfo).to receive(:getaddrinfo).and_call_original
        allow(Addrinfo).to receive(:getaddrinfo).with("idp.example.com", nil, nil, :STREAM) do
          sleep(1)
          [Addrinfo.tcp("93.184.215.14", 0)]
        end
        keys_request
      end

      it "abandons the resolution, logs it and sends no request" do
        duration = elapsed_time { expect(provider_keys.signing_keys(keys_url, kid: "key-1")).to be_nil }

        expect(duration).to be_between(0.2, 10)
        expect(keys_request).not_to have_been_requested
        expect(Rails.logger).to have_received(:warn).once.with(failure_log("keys", error_class: "Timeout::Error"))
      end
    end

    context "when the discovery and keys requests together exceed it" do
      before do
        stub_const("#{described_class}::REQUESTS_TIME_LIMIT", 0.6)
        stub_request(:get, discovery_url).to_return do
          sleep(0.4)
          {body: discovery_document.to_json}
        end
        stub_request(:get, keys_url).to_return do
          sleep(0.5)
          {body: {"keys" => [signing_key]}.to_json}
        end
      end

      it "is shared by the discovery and keys requests" do
        duration = elapsed_time do
          expect(provider_keys.discovery(discovery_url)).to eq(discovery_document)
          expect(provider_keys.signing_keys(keys_url, kid: "key-1")).to be_nil
        end

        expect(duration).to be_between(0.6, 10)
        expect(Rails.logger).to have_received(:warn).once.with(failure_log("keys", error_class: "Timeout::Error"))
      end
    end

    context "when it is spent" do
      before do
        stub_const("#{described_class}::REQUESTS_TIME_LIMIT", 0)
        allow(LagoHttpClient::Client).to receive(:new).and_call_original
      end

      it "starts no request" do
        expect(provider_keys.discovery(discovery_url)).to be_nil

        expect(LagoHttpClient::Client).not_to have_received(:new)
        expect(Rails.logger).to have_received(:warn).once.with(failure_log("discovery", error_class: "Timeout::Error"))
      end
    end

    context "when the document is read from and written to the cache" do
      let(:cache_calls_in_timeout) { [] }

      before do
        stub_document(discovery_url, discovery_document)
        in_timeout = false
        allow(Timeout).to receive(:timeout).and_wrap_original do |original, *args, &block|
          in_timeout = true
          original.call(*args, &block)
        ensure
          in_timeout = false
        end
        %i[read write].each do |cache_method|
          allow(Rails.cache).to receive(cache_method).and_wrap_original do |original, *args, **options|
            cache_calls_in_timeout << in_timeout
            original.call(*args, **options)
          end
        end
      end

      it "does not cover the cache" do
        provider_keys.discovery(discovery_url)

        expect(cache_calls_in_timeout).to eq([false, false])
      end
    end
  end
end
