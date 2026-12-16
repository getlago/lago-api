# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Netsuite::UpdateService do
  include_context "with mocked security logger"

  let(:integration) { create(:netsuite_integration, organization:) }

  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:membership, refind: true) { create(:membership) }

  describe "#call" do
    subject(:service_call) { described_class.call(integration:, params: update_args) }

    before { integration }

    let(:name) { "Netsuite 1" }
    let(:script_endpoint_url) { Faker::Internet.url }

    let(:update_args) do
      {
        name:,
        code: "netsuite1",
        script_endpoint_url:
      }
    end

    context "without premium license" do
      it "returns an error" do
        result = service_call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("premium_integration_missing")
      end
    end

    context "with premium license", :premium do
      context "with netsuite premium integration not present" do
        it "returns an error" do
          result = service_call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ForbiddenFailure)
          expect(result.error.code).to eq("premium_integration_missing")
        end
      end

      context "with netsuite premium integration present" do
        before do
          organization.update!(premium_integrations: ["netsuite"])
        end

        context "with an integration of another type" do
          let(:integration) { create(:anrok_integration, organization:) }

          it "returns a not found error and leaves the integration unchanged" do
            result = service_call

            expect(result).not_to be_success
            expect(result.error).to be_a(BaseService::NotFoundFailure)
            expect(result.error.message).to eq("integration_not_found")
            expect(integration.reload.name).not_to eq(name)
          end
        end

        context "without validation errors" do
          it "updates an integration" do
            service_call

            integration = Integrations::NetsuiteIntegration.order(:updated_at).last
            expect(integration.name).to eq(name)
            expect(integration.script_endpoint_url).to eq(script_endpoint_url)
          end

          it "returns an integration in result object" do
            result = service_call

            expect(result.integration).to be_a(Integrations::NetsuiteIntegration)
          end

          it_behaves_like "produces a security log", "integration.updated" do
            before { service_call }
          end

          it "calls Integrations::Aggregator::SendRestletEndpointJob" do
            service_call

            expect(Integrations::Aggregator::SendRestletEndpointJob).to have_been_enqueued.with(integration:)
          end

          it "calls Integrations::Aggregator::PerformSyncJob" do
            expect { service_call }.to have_enqueued_job(Integrations::Aggregator::PerformSyncJob)
          end
        end

        context "with credentials" do
          let(:connections_url) { "https://api.nango.dev/connections" }
          let(:masked) { "#{Types::ObfuscatedStringType::PREFIX}xyz" }
          let(:integration) do
            create(
              :netsuite_integration,
              organization:,
              secrets: {connection_id: "nango-connection", client_secret: "old-client-secret", token_secret: "old-token-secret"}.to_json,
              settings: {
                account_id: "acc_12345",
                client_id: "cli_12345",
                token_id: "old-token-id",
                script_endpoint_url: "https://example.com/old",
                legacy_script: false
              }
            )
          end
          let(:stored_credentials) do
            {
              account_id: "acc_12345",
              client_id: "cli_12345",
              client_secret: "old-client-secret",
              token_id: "old-token-id",
              token_secret: "old-token-secret"
            }
          end
          let(:nango_status) { 200 }

          before do
            stub_request(:post, connections_url)
              .to_return(status: nango_status, body: {connection_id: "nango-connection"}.to_json, headers: {"Content-Type" => "application/json"})
          end

          def nango_body(credentials, account_id)
            body = {
              provider_config_key: "netsuite-tba",
              connection_id: "nango-connection",
              credentials: {
                type: "TBA",
                token_id: credentials[:token_id],
                token_secret: credentials[:token_secret],
                config_override: {client_id: credentials[:client_id], client_secret: credentials[:client_secret]}
              },
              tags: {organization_id: organization.id}
            }
            body[:connection_config] = {accountId: account_id}
            body.to_json
          end

          shared_examples "a credential rotation" do |expected_changes|
            it "sends the full TBA set to Nango once, then saves it on the same connection" do
              result = service_call

              expect(result).to be_success
              # Nango requires the account id on every update: a changed one as typed, else Lago's stored copy.
              account_id = expected_changes.key?(:account_id) ? update_args[:account_id].strip : stored_credentials[:account_id]
              expect(WebMock).to have_requested(:post, connections_url)
                .with(body: nango_body(stored_credentials.merge(expected_changes), account_id)).once

              integration.reload
              expect(integration.connection_id).to eq("nango-connection")
              stored_credentials.merge(expected_changes).each do |field, value|
                expect(integration.public_send(field)).to eq(value)
              end
            end
          end

          shared_examples "a refused update without Nango call" do |field, code|
            it "returns a validation error and changes nothing" do
              result = service_call

              expect(result).not_to be_success
              expect(result.error).to be_a(BaseService::ValidationFailure)
              expect(result.error.messages[field]).to eq([code])
              expect(WebMock).not_to have_requested(:post, connections_url)

              integration.reload
              expect(integration.name).to eq("Accounting integration 1")
              stored_credentials.each { |f, value| expect(integration.public_send(f)).to eq(value) }
            end
          end

          context "with a new token pair" do
            let(:update_args) { {name:, token_id: "new-token-id", token_secret: "new-token-secret"} }

            it_behaves_like "a credential rotation", {token_id: "new-token-id", token_secret: "new-token-secret"}
          end

          context "with a new token secret only" do
            let(:update_args) { {token_secret: "new-token-secret"} }

            it_behaves_like "a credential rotation", {token_secret: "new-token-secret"}
          end

          context "with a new client secret only" do
            let(:update_args) { {client_secret: "new-client-secret"} }

            it_behaves_like "a credential rotation", {client_secret: "new-client-secret"}
          end

          context "with a new client pair" do
            let(:update_args) { {client_id: "cli_67890", client_secret: "new-client-secret"} }

            it_behaves_like "a credential rotation", {client_id: "cli_67890", client_secret: "new-client-secret"}
          end

          context "with a new account id that the setter normalizes" do
            let(:update_args) { {account_id: " ACC 67890 "} }

            it_behaves_like "a credential rotation", {account_id: "acc-67890"}
          end

          context "with a new sandbox account id" do
            let(:update_args) { {account_id: "1234567_SB1"} }

            it_behaves_like "a credential rotation", {account_id: "1234567_sb1"}
          end

          context "with the stored account id in another case" do
            let(:update_args) { {name:, account_id: "ACC_12345 "} }

            it "does not call Nango and saves the name" do
              expect(service_call).to be_success
              expect(WebMock).not_to have_requested(:post, connections_url)
              expect(integration.reload.name).to eq(name)
            end
          end

          context "with the current lago-front payload" do
            let(:update_args) do
              {
                name:,
                code: integration.code,
                script_endpoint_url: "https://example.com/old",
                account_id: "acc_12345",
                client_id: "cli_12345",
                client_secret: masked,
                token_id: "old-token-id",
                token_secret: masked,
                connection_id: "nango-connection",
                sync_invoices: true
              }
            end

            it "saves the name, keeps the credentials and does not call Nango" do
              result = service_call

              expect(result).to be_success
              expect(WebMock).not_to have_requested(:post, connections_url)

              integration.reload
              expect(integration.name).to eq(name)
              expect(integration.sync_invoices).to be(true)
              stored_credentials.each { |field, value| expect(integration.public_send(field)).to eq(value) }
              expect(Integrations::Aggregator::SendRestletEndpointJob).not_to have_been_enqueued
            end
          end

          context "with masked secrets on an integration without a token pair" do
            let(:integration) { create(:netsuite_integration, organization:) }
            let(:update_args) { {name:, client_secret: masked, token_id: nil, token_secret: masked} }

            it "saves the name and does not call Nango" do
              expect(service_call).to be_success
              expect(WebMock).not_to have_requested(:post, connections_url)
              expect(integration.reload.name).to eq(name)
            end
          end

          context "with an empty token pair on an integration without a token pair" do
            let(:integration) { create(:netsuite_integration, organization:) }
            let(:update_args) { {name:, token_id: "", token_secret: ""} }

            it "saves the name and does not call Nango" do
              expect(service_call).to be_success
              expect(WebMock).not_to have_requested(:post, connections_url)
              expect(integration.reload.name).to eq(name)
            end
          end

          context "with a new token id without a token secret" do
            let(:update_args) { {name:, token_id: "new-token-id"} }

            it_behaves_like "a refused update without Nango call", :token_secret, "value_is_mandatory"
          end

          context "with a new token id and a masked token secret" do
            let(:update_args) { {name:, token_id: "new-token-id", token_secret: masked} }

            it_behaves_like "a refused update without Nango call", :token_secret, "value_is_mandatory"
          end

          context "with a blank token id and a masked token secret" do
            let(:update_args) { {name:, token_id: "", token_secret: masked} }

            it_behaves_like "a refused update without Nango call", :token_id, "value_is_mandatory"
          end

          context "with a new client id only" do
            let(:update_args) { {client_id: "cli_67890"} }

            it_behaves_like "a refused update without Nango call", :client_secret, "value_is_mandatory"
          end

          context "with a new client id and a masked client secret" do
            let(:update_args) { {name:, client_id: "cli_67890", client_secret: masked} }

            it_behaves_like "a refused update without Nango call", :client_secret, "value_is_mandatory"
          end

          context "with a token secret and no token id sent or stored" do
            let(:integration) do
              create(
                :netsuite_integration,
                organization:,
                secrets: {connection_id: "nango-connection", client_secret: "old-client-secret"}.to_json,
                settings: {account_id: "acc_12345", client_id: "cli_12345", script_endpoint_url: "https://example.com/old"}
              )
            end
            let(:stored_credentials) do
              {account_id: "acc_12345", client_id: "cli_12345", client_secret: "old-client-secret", token_id: nil, token_secret: nil}
            end
            let(:update_args) { {name:, token_secret: "new-token-secret"} }

            it_behaves_like "a refused update without Nango call", :token_id, "value_is_mandatory"

            context "when only the client secret is sent" do
              let(:update_args) { {name:, client_secret: "new-client-secret"} }

              it_behaves_like "a refused update without Nango call", :token_id, "value_is_mandatory"
            end
          end

          context "with a blanked client secret" do
            let(:update_args) { {name:, client_secret: ""} }

            it_behaves_like "a refused update without Nango call", :client_secret, "value_is_mandatory"
          end

          context "with new credentials and the code of another integration" do
            let(:other_integration) { create(:anrok_integration, organization:) }
            let(:update_args) { {name:, code: other_integration.code, token_id: "new-token-id", token_secret: "new-token-secret"} }

            it_behaves_like "a refused update without Nango call", :code, "value_already_exist"
          end

          context "with new credentials and a blank script endpoint url" do
            let(:update_args) { {name:, script_endpoint_url: "", client_secret: "new-client-secret"} }

            it_behaves_like "a refused update without Nango call", :script_endpoint_url, "value_is_mandatory"
          end

          context "when Nango fails" do
            let(:nango_status) { 500 }
            let(:update_args) { {name:, token_id: "new-token-id", token_secret: "new-token-secret"} }

            it "returns a third party failure and changes nothing in Lago" do
              result = service_call

              expect(result).not_to be_success
              expect(result.error).to be_a(BaseService::ThirdPartyFailure)
              expect(result.error.error_code).to eq("connection_update_failed")
              expect(WebMock).to have_requested(:post, connections_url).once

              integration.reload
              expect(integration.name).to eq("Accounting integration 1")
              stored_credentials.each { |field, value| expect(integration.public_send(field)).to eq(value) }
            end
          end

          context "with a sync only update" do
            let(:update_args) { {sync_invoices: true, sync_payments: true} }

            it "saves the flags and does not call Nango" do
              expect(service_call).to be_success
              expect(WebMock).not_to have_requested(:post, connections_url)
              expect(integration.reload).to have_attributes(sync_invoices: true, sync_payments: true)
            end
          end
        end

        context "with validation error" do
          let(:name) { nil }

          it "returns an error" do
            result = service_call

            expect(result).not_to be_success
            expect(result.error).to be_a(BaseService::ValidationFailure)
            expect(result.error.messages[:name]).to eq(["value_is_mandatory"])
          end
        end
      end
    end
  end
end
