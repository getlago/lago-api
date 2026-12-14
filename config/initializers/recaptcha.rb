# frozen_string_literal: true

# Fail the deploy instead of silently breaking every password reset when
# LAGO_RECAPTCHA_PASSWORD_RESET is on without LAGO_RECAPTCHA_SECRET_KEY.
Rails.application.config.after_initialize do
  Signups::VerifyCaptchaService.validate!
end
