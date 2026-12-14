# frozen_string_literal: true

module Mutations
  module PasswordResets
    class Create < BaseMutation
      include GuardsSignupAttempts

      graphql_name "CreatePasswordReset"
      description "Creates a new password reset"

      argument :email, String, required: true
      captcha_token_argument
      field :id, String, null: false

      # The response, and the work done before it, are the same whether or not the email belongs to a
      # user: the lookup and the reset happen in a job. So the mutation cannot be used to find out which
      # addresses have an account. The id is random and not tied to any record.
      # When captcha enforcement is on (LAGO_RECAPTCHA_PASSWORD_RESET), the captcha is checked first and the guard
      # counts the per-IP limit itself, so refused tokens use up none of the limits and the per-IP hit is not doubled.
      # Otherwise (self-hosted, or before the rollout switch is flipped) the per-IP / per-email limits stand alone.
      def resolve(email:, captcha_token: nil)
        if ::Signups::VerifyCaptchaService.password_reset_enforced?
          guard_error = signup_guard_error(:password_reset, captcha_token:)
          return guard_error if guard_error
          return too_many_attempts_error if ::Auth::AttemptsThrottle.hit!(:password_reset_per_email, email)
        else
          over_ip_limit = ::Auth::AttemptsThrottle.hit!(:password_reset_per_ip, client_ip)
          over_email_limit = ::Auth::AttemptsThrottle.hit!(:password_reset_per_email, email)
          return too_many_attempts_error if over_ip_limit || over_email_limit
        end

        ::PasswordResets::CreateJob.perform_later(email)

        {id: SecureRandom.uuid}
      end
    end
  end
end
