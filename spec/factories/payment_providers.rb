# frozen_string_literal: true

FactoryBot.define do
  factory :stripe_provider, class: "PaymentProviders::StripeProvider" do
    organization
    type { "PaymentProviders::StripeProvider" }
    code { "stripe_account_#{SecureRandom.uuid}" }
    name { "Stripe Account 1" }

    secrets do
      {secret_key: "sk_test_#{SecureRandom.uuid}"}.to_json
    end

    settings do
      {success_redirect_url:}
    end

    transient do
      success_redirect_url { Faker::Internet.url }
    end
  end

  factory :gocardless_provider, class: "PaymentProviders::GocardlessProvider" do
    organization
    type { "PaymentProviders::GocardlessProvider" }
    code { "gocardless_account_#{SecureRandom.uuid}" }
    name { "GoCardless Account 1" }

    secrets do
      {access_token: SecureRandom.uuid}.to_json
    end

    settings do
      {success_redirect_url:}
    end

    transient do
      success_redirect_url { Faker::Internet.url }
    end
  end

  factory :adyen_provider, class: "PaymentProviders::AdyenProvider" do
    organization
    type { "PaymentProviders::AdyenProvider" }
    code { "adyen_account_#{SecureRandom.uuid}" }
    name { "Adyen Account 1" }

    secrets do
      {api_key:, hmac_key:}.to_json
    end

    settings do
      {live_prefix:, merchant_account:, success_redirect_url:}
    end

    transient do
      api_key { SecureRandom.uuid }
      merchant_account { Faker::Company.duns_number }
      live_prefix { Faker::Internet.domain_word }
      hmac_key { SecureRandom.uuid }
      success_redirect_url { Faker::Internet.url }
    end
  end

  factory :cashfree_provider, class: "PaymentProviders::CashfreeProvider" do
    organization
    type { "PaymentProviders::CashfreeProvider" }
    code { "cashfree_account_#{SecureRandom.uuid}" }
    name { "Cashfree Account 1" }

    secrets do
      {client_id: SecureRandom.uuid, client_secret: SecureRandom.uuid}.to_json
    end

    settings do
      {success_redirect_url:}
    end

    transient do
      success_redirect_url { Faker::Internet.url }
    end
  end

  factory :moneyhash_provider, class: "PaymentProviders::MoneyhashProvider" do
    organization
    type { "PaymentProviders::MoneyhashProvider" }
    name { "MoneyHash" }
    code { "moneyhash_#{SecureRandom.uuid}" }

    secrets do
      {api_key:}.to_json
    end

    settings do
      {success_redirect_url:, flow_id:}
    end

    transient do
      api_key { SecureRandom.uuid }
      success_redirect_url { Faker::Internet.url }
      flow_id { SecureRandom.uuid[0..19] }
    end
  end

  factory :whop_provider, class: "PaymentProviders::WhopProvider" do
    organization
    type { "PaymentProviders::WhopProvider" }
    name { "Whop" }
    code { "whop_#{SecureRandom.uuid}" }
    secrets do
      {api_key:, webhook_secret:}.to_json
    end

    settings do
      {account_id:, sandbox:, webhook_id:, success_redirect_url:}
    end

    transient do
      api_key { "apik_#{SecureRandom.hex(16)}" }
      account_id { "biz_#{SecureRandom.alphanumeric(14)}" }
      sandbox { false }
      webhook_id { "hook_#{SecureRandom.alphanumeric(14)}" }
      webhook_secret { "ws_#{SecureRandom.hex(32)}" }
      success_redirect_url { Faker::Internet.url(scheme: "https") }
    end
  end

  factory :checkout_com_provider, class: "PaymentProviders::CheckoutComProvider" do
    organization
    type { "PaymentProviders::CheckoutComProvider" }
    name { "Checkout.com" }
    code { "checkout_com_#{SecureRandom.uuid}" }
    secrets do
      {secret_key:, webhook_secret:}.to_json
    end

    settings do
      {api_prefix:, processing_channel_id:, success_redirect_url:}
    end

    transient do
      secret_key { "sk_sbox_#{SecureRandom.hex(13)}" }
      webhook_secret { SecureRandom.hex(32) }
      api_prefix { "abcd1234" }
      processing_channel_id { "pc_#{SecureRandom.hex(13)}" }
      success_redirect_url { Faker::Internet.url }
    end
  end

  factory :flutterwave_provider, class: "PaymentProviders::FlutterwaveProvider" do
    organization
    type { "PaymentProviders::FlutterwaveProvider" }
    name { "Flutterwave" }
    code { "flutterwave_#{SecureRandom.uuid}" }
    secrets do
      {secret_key:, webhook_secret:}.to_json
    end

    settings do
      {success_redirect_url:}
    end

    transient do
      secret_key { "FLWSECK-#{SecureRandom.uuid}" }
      success_redirect_url { Faker::Internet.url }
      webhook_secret { SecureRandom.hex(32) }
    end
  end
end
