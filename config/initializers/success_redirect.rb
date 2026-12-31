# frozen_string_literal: true

# The origins a request may send its payer back to. Unset, every success_redirect_url is refused.
Rails.application.config.success_redirect_allowed_origins =
  LagoApi::Application.origins_of(ENV["LAGO_SUCCESS_REDIRECT_ALLOWED_ORIGINS"], name: "LAGO_SUCCESS_REDIRECT_ALLOWED_ORIGINS")
