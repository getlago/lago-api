# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::PasswordResets::Create do
  include_context "with mocked security logger"

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership) { create_default(:membership, organization:) }
  let(:user) { membership.user }
  let(:email) { user.email }
  # A fresh store per example, so the counters do not carry over between examples.
  let(:cache) { ActiveSupport::Cache::MemoryStore.new }

  let(:mutation) do
    <<~GQL
      mutation($input: CreatePasswordResetInput!) {
        createPasswordReset(input: $input) {
          id
        }
      }
    GQL
  end

  before { Auth::AttemptsThrottle.store = cache }

  def request_reset(email)
    execute_graphql(query: mutation, variables: {input: {email:}})
  end

  context "with a valid user" do
    subject(:result) { request_reset(email) }

    it "enqueues the password reset job and returns an id" do
      expect { result }.to have_enqueued_job(PasswordResets::CreateJob).with(email)

      expect(result["data"]["createPasswordReset"]["id"]).to be_present
    end

    it "creates a password reset once the job runs" do
      expect { perform_enqueued_jobs(only: PasswordResets::CreateJob) { result } }
        .to change(PasswordReset.where(user:), :count).by(1)
    end

    it_behaves_like "produces a security log", "user.password_reset_requested" do
      before { perform_enqueued_jobs(only: PasswordResets::CreateJob) { result } }
    end
  end

  context "with an unknown email" do
    it "returns the same response and does the same work as for a known email" do
      known = request_reset(user.email)

      expect { request_reset("nobody@example.com") }
        .to have_enqueued_job(PasswordResets::CreateJob).with("nobody@example.com")

      unknown = request_reset("nobody@example.com")

      expect(unknown["errors"]).to be_nil
      expect(unknown["data"]["createPasswordReset"]["id"]).to match(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/)
      expect(unknown.to_json.length).to eq(known.to_json.length)
    end

    it "does not create a password reset once the job runs" do
      expect { perform_enqueued_jobs(only: PasswordResets::CreateJob) { request_reset("nobody@example.com") } }
        .not_to change(PasswordReset, :count)
    end
  end

  it "does not return the password reset id" do
    result = perform_enqueued_jobs(only: PasswordResets::CreateJob) { request_reset(email) }

    expect(result["data"]["createPasswordReset"]["id"]).not_to eq(PasswordReset.last.id)
  end

  context "with captcha enforcement off (default)" do
    it "does not call Google and needs no captcha token, even when a reCAPTCHA key is set" do
      stub_recaptcha_siteverify(action: Signups::VerifyCaptchaService::PASSWORD_RESET)

      expect { request_reset(email) }.to have_enqueued_job(PasswordResets::CreateJob).with(email)
      expect(a_request(:post, Signups::VerifyCaptchaService::SITEVERIFY_URL)).not_to have_been_made
    end

    it "accepts and ignores a captcha token (rollout step 2: the front sends it before the flag is flipped)" do
      stub_recaptcha_siteverify(action: Signups::VerifyCaptchaService::PASSWORD_RESET)

      expect { execute_graphql(query: mutation, variables: {input: {email:, captchaToken: "captcha-token"}}) }
        .to have_enqueued_job(PasswordResets::CreateJob).with(email)
      expect(a_request(:post, Signups::VerifyCaptchaService::SITEVERIFY_URL)).not_to have_been_made
    end
  end

  context "with captcha enforcement on" do
    let(:request) { instance_double(ActionDispatch::Request, remote_ip: "203.0.113.10") }

    before do
      stub_const("ENV", ENV.to_h.merge("LAGO_RECAPTCHA_PASSWORD_RESET" => "true"))
      stub_recaptcha_siteverify(action: Signups::VerifyCaptchaService::PASSWORD_RESET)
    end

    def request_reset(email, captcha_token: "captcha-token")
      execute_graphql(query: mutation, request:, variables: {input: {email:, captchaToken: captcha_token}})
    end

    def error_code(result)
      result["errors"].first.dig("extensions", "code")
    end

    it "verifies the captcha and enqueues the password reset job" do
      expect { request_reset(email) }.to have_enqueued_job(PasswordResets::CreateJob).with(email)

      expect(a_request(:post, Signups::VerifyCaptchaService::SITEVERIFY_URL)).to have_been_made.once
    end

    it "refuses a request without a captcha token and does not call Google" do
      result = nil
      expect { result = request_reset(email, captcha_token: nil) }.not_to have_enqueued_job(PasswordResets::CreateJob)

      expect(error_code(result)).to eq("captcha_failed")
      expect(a_request(:post, Signups::VerifyCaptchaService::SITEVERIFY_URL)).not_to have_been_made
    end

    it "refuses a low score" do
      stub_recaptcha_siteverify(action: Signups::VerifyCaptchaService::PASSWORD_RESET, score: 0.1)

      result = nil
      expect { result = request_reset(email) }.not_to have_enqueued_job(PasswordResets::CreateJob)
      expect(error_code(result)).to eq("captcha_failed")
    end

    it "refuses a token issued for another action" do
      stub_recaptcha_siteverify(action: Signups::VerifyCaptchaService::SIGNUP)

      expect(error_code(request_reset(email))).to eq("captcha_failed")
    end

    it "returns captcha_unavailable when Google is unreachable, without enqueuing" do
      stub_request(:post, Signups::VerifyCaptchaService::SITEVERIFY_URL).to_return(status: 500)

      result = nil
      expect { result = request_reset(email) }.not_to have_enqueued_job(PasswordResets::CreateJob)
      expect(error_code(result)).to eq("captcha_unavailable")
    end

    it "enforces the per-IP limit (10/h) before any Google call once the captcha passes" do
      expect { 10.times { |i| request_reset("user-#{i}@example.com") } }
        .to have_enqueued_job(PasswordResets::CreateJob).exactly(10).times

      WebMock.reset_executed_requests!
      expect(error_code(request_reset("another@example.com"))).to eq("too_many_requests")
      expect(a_request(:post, Signups::VerifyCaptchaService::SITEVERIFY_URL)).not_to have_been_made
    end

    it "does not count refused captchas against the email limit" do
      stub_recaptcha_siteverify(action: Signups::VerifyCaptchaService::PASSWORD_RESET, score: 0.1)
      5.times { request_reset(email) }

      stub_recaptcha_siteverify(action: Signups::VerifyCaptchaService::PASSWORD_RESET)
      expect { request_reset(email) }.to have_enqueued_job(PasswordResets::CreateJob)
    end

    it "still allows 3 requests per email per hour once the captcha passes" do
      expect { 3.times { request_reset(email) } }.to have_enqueued_job(PasswordResets::CreateJob).exactly(3).times

      expect(error_code(request_reset(email))).to eq("too_many_requests")
    end
  end

  context "with attempts throttling" do
    it "allows 3 requests per email per hour" do
      expect { 3.times { request_reset(email) } }.to have_enqueued_job(PasswordResets::CreateJob).exactly(3).times

      result = nil
      expect { result = request_reset(email) }.not_to have_enqueued_job(PasswordResets::CreateJob)
      expect(result["errors"].first.dig("extensions", "code")).to eq("too_many_requests")
    end

    context "when the requests come from one client IP" do
      let(:request) { instance_double(ActionDispatch::Request, remote_ip: "203.0.113.10") }

      def request_reset(email)
        execute_graphql(query: mutation, request:, variables: {input: {email:}})
      end

      it "allows 10 requests per hour across emails" do
        expect { 10.times { |i| request_reset("user-#{i}@example.com") } }
          .to have_enqueued_job(PasswordResets::CreateJob).exactly(10).times

        result = nil
        expect { result = request_reset(email) }.not_to have_enqueued_job(PasswordResets::CreateJob)
        expect(result["errors"].first.dig("extensions", "code")).to eq("too_many_requests")
      end
    end
  end
end
