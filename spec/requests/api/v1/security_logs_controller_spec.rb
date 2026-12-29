# frozen_string_literal: true

require "rails_helper"

RSpec.describe Api::V1::SecurityLogsController, clickhouse: true do
  let(:logs) do
    [
      {logged_at: 1.hour.ago, log_type: "user", log_event: "user.signed_in", user_id: user.id, api_key_id: nil},
      {logged_at: 2.hours.ago, log_type: "user", log_event: "other", user_id: other_user.id, api_key_id: nil},
      {logged_at: 3.hours.ago, log_type: "api_key", log_event: "other", user_id: nil, api_key_id: api_key.id}
    ].map do |data|
      build(:clickhouse_security_log, organization:, log_id: SecureRandom.uuid, created_at: data[:logged_at], **data)
    end
  end

  let(:stored_ids) { logs.map(&:log_id) }
  let(:user) { create(:membership, organization:).user }
  let(:other_user) { create(:membership, organization:).user }
  let(:api_key) { organization.api_keys.sole }
  let(:organization) { create(:organization) }
  let(:params) { {} }
  let(:returned_ids) { json[:security_logs].map { |l| l[:log_id] } }

  before do
    Clickhouse::SecurityLog.insert_all(logs.map(&:attributes)) # rubocop:disable Rails/SkipsModelValidations
  end

  describe "GET /api/v1/security_logs" do
    subject { get_with_token(organization, "/api/v1/security_logs", params) }

    let(:params) { {to_date: Time.current.iso8601} }

    context "with a free organization" do
      it "returns a forbidden error" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json[:error]).to eq("Forbidden")
        expect(json[:code]).to eq("feature_unavailable")
      end
    end

    context "with a premium organization without the `security_logs` feature", :premium do
      it "returns a forbidden error" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json[:code]).to eq("forbidden")
      end
    end

    context "with a premium organization with the `security_logs` feature", :premium do
      before { organization.update!(premium_integrations: ["security_logs"]) }

      include_examples "requires API permission", "security_log", "read"

      context "without filters" do
        it "returns security logs" do
          subject

          expect(response).to have_http_status(:success)
          expect(returned_ids).to eq(stored_ids)
        end
      end

      context "when a log has NULL map values" do
        let(:null_value_log) do
          create(
            :clickhouse_security_log,
            organization:,
            logged_at: 30.minutes.ago,
            created_at: 30.minutes.ago,
            log_type: "api_key",
            log_event: "api_key.rotated",
            api_key_id: api_key.id,
            user_id: nil,
            resources: {"name" => nil, "value_ending" => '{"deleted":"A","added":"B"}'},
            device_info: {"os" => nil, "browser" => "Chrome"}
          )
        end

        before { null_value_log }

        it "returns the log with null for the NULL values" do
          subject

          expect(response).to have_http_status(:success)
          entry = json[:security_logs].find { |l| l[:log_id] == null_value_log.log_id }
          expect(entry[:resources]).to eq({name: nil, value_ending: {deleted: "A", added: "B"}})
          expect(entry[:device_info]).to eq({os: nil, browser: "Chrome"})
        end
      end

      context "when to_date is missing" do
        let(:params) { {} }

        it "returns a validation error" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:error_details]).to include(:to_date)
        end
      end

      context "when to_date is missing and from_date is invalid" do
        let(:params) { {from_date: "nope"} }

        it "returns the value_is_mandatory validation error on to_date" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:error_details]).to eq(to_date: ["value_is_mandatory"])
        end
      end

      context "when from_date is invalid" do
        let(:params) { {from_date: "nope", to_date: Time.current.iso8601} }

        it "returns the invalid_date validation error on from_date" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:error_details]).to eq(from_date: ["invalid_date"])
        end
      end

      context "when from_date is an empty string" do
        let(:params) { {from_date: "", to_date: Time.current.iso8601} }

        it "returns the invalid_date validation error on from_date" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:error_details]).to eq(from_date: ["invalid_date"])
        end
      end

      context "when to_date is invalid" do
        let(:params) { {to_date: "nope"} }

        it "returns the invalid_date validation error on to_date" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:error_details]).to eq(to_date: ["invalid_date"])
        end
      end

      context "when from_date and to_date are both invalid" do
        let(:params) { {from_date: "nope", to_date: "nope"} }

        it "returns the invalid_date validation error on from_date only" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:error_details]).to eq(from_date: ["invalid_date"])
        end
      end

      context "when filtering by from_date" do
        let(:params) { {to_date: Time.current.iso8601, from_date: 2.5.hours.ago.iso8601} }

        it "returns security logs for the specified date range" do
          subject

          expect(response).to have_http_status(:success)
          expect(returned_ids).to eq(stored_ids[..1])
        end
      end

      context "when filtering by user_ids" do
        let(:params) { {to_date: Time.current.iso8601, user_ids: [user.id]} }

        it "returns security logs for the specified filter" do
          subject

          expect(response).to have_http_status(:success)
          expect(returned_ids).to contain_exactly(stored_ids.first)
        end
      end

      context "when filtering by api_key_ids" do
        let(:params) { {to_date: Time.current.iso8601, api_key_ids: [api_key.id]} }

        it "returns security logs for the specified filter" do
          subject

          expect(response).to have_http_status(:success)
          expect(returned_ids).to contain_exactly(stored_ids.last)
        end
      end

      context "when filtering by log_types" do
        let(:params) { {to_date: Time.current.iso8601, log_types: ["user"]} }

        it "returns security logs for the specified filter" do
          subject

          expect(response).to have_http_status(:success)
          expect(returned_ids).to eq(stored_ids[..1])
        end
      end

      context "when filtering by log_events" do
        let(:params) { {to_date: Time.current.iso8601, log_events: ["user.signed_in"]} }

        it "returns security logs for the specified filter" do
          subject

          expect(response).to have_http_status(:success)
          expect(returned_ids).to contain_exactly(stored_ids.first)
        end

        context "with several log events" do
          let(:params) { {to_date: Time.current.iso8601, log_events: ["user.signed_in", "other"]} }

          it "returns the security logs of each log event" do
            subject

            expect(response).to have_http_status(:success)
            expect(returned_ids).to eq(stored_ids)
          end
        end
      end

      context "when a list filter is not a list" do
        %i[user_ids api_key_ids log_types log_events].each do |filter|
          {"a single value" => "unknown", "a hash" => {a: "unknown"}, "a list of hashes" => [{a: "unknown"}]}.each do |shape, value|
            context "with #{shape} for #{filter}" do
              let(:params) { {:to_date => Time.current.iso8601, filter => value} }

              it "ignores the filter" do
                subject

                expect(response).to have_http_status(:success)
                expect(returned_ids).to eq(stored_ids)
              end
            end
          end
        end
      end

      context "with pagination" do
        let(:params) { {to_date: Time.current.iso8601, page: 1, per_page: 1} }

        it "returns security logs with correct meta data" do
          subject

          expect(response).to have_http_status(:success)
          expect(returned_ids).to contain_exactly(stored_ids.first)
          expect(json[:meta][:current_page]).to eq(1)
          expect(json[:meta][:next_page]).to eq(2)
          expect(json[:meta][:prev_page]).to eq(nil)
          expect(json[:meta][:total_pages]).to eq(3)
          expect(json[:meta][:total_count]).to eq(3)
        end
      end
    end
  end

  describe "GET /api/v1/security_logs/:log_id" do
    subject { get_with_token(organization, "/api/v1/security_logs/#{stored_ids.first}", params) }

    context "with a free organization" do
      it "returns a forbidden error" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json[:error]).to eq("Forbidden")
        expect(json[:code]).to eq("feature_unavailable")
      end
    end

    context "with a premium organization without the `security_logs` feature", :premium do
      it "returns a forbidden error" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json[:code]).to eq("forbidden")
      end
    end

    context "with a premium organization with the `security_logs` feature", :premium do
      before { organization.update!(premium_integrations: ["security_logs"]) }

      include_examples "requires API permission", "security_log", "read"

      it "returns security log" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:security_log][:log_id]).to eq(stored_ids.first)
      end

      context "when ClickHouse is not available" do
        before { allow(SecurityLogsQuery).to receive(:available?).and_return(false) }

        it "returns a forbidden error, as the list does" do
          subject

          expect(response).to have_http_status(:forbidden)
          expect(json).to eq(status: 403, error: "Forbidden", code: "feature_unavailable")
        end
      end

      context "when security log does not exist" do
        subject { get_with_token(organization, "/api/v1/security_logs/unknown", params) }

        it "returns not found error" do
          subject

          expect(response).to be_not_found_error("security_log")
        end
      end
    end
  end
end
