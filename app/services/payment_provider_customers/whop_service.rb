# frozen_string_literal: true

module PaymentProviderCustomers
  class WhopService < BaseService
    include Customers::PaymentProviderFinder
    include TypedResults

    RESULTS = {
      create: BaseResult[:whop_customer, :checkout_url, :payment_method],
      update: BaseResult,
      generate_checkout_url: BaseResult[:checkout_url],
      attach_payment_method: BaseResult[:whop_customer, :payment_method]
    }.freeze

    private

    attr_accessor :whop_customer

    delegate :customer, to: :whop_customer

    # Whop creates the member when the buyer saves a payment method, so a synced customer gets a setup link. A customer
    # connected to an existing member takes its most recent usable method, or gets a setup link when Lago has none it
    # can charge: the member has no method, or only one Lago discarded.
    def create(whop_customer)
      @whop_customer = whop_customer
      result.whop_customer = whop_customer
      return result.not_found_failure!(resource: "whop_payment_provider") unless whop_payment_provider

      latest = latest_payment_method if whop_customer.provider_customer_id?
      return result if result.failure?

      if latest
        attach_payment_method(whop_customer, member_id: whop_customer.provider_customer_id, payment_method_id: latest["id"],
          payment_instrument: latest)
        return result if result.failure? || whop_customer.payment_methods.exists?
      end

      generate_checkout_url(whop_customer)
    end

    def update(whop_customer)
      @whop_customer = whop_customer
      result
    end

    def generate_checkout_url(whop_customer, send_webhook: true)
      @whop_customer = whop_customer
      return result.not_found_failure!(resource: "whop_payment_provider") unless whop_payment_provider
      # Nobody would receive the link.
      return result if send_webhook && customer.organization.webhook_endpoints.none?

      checkout_configuration = client.create_checkout_configuration(
        account_id: whop_payment_provider.account_id,
        mode: "setup",
        currency: (customer.currency.presence || customer.organization_default_currency).to_s.downcase,
        redirect_url: whop_payment_provider.success_redirect_url.presence || PaymentProviders::WhopProvider::SUCCESS_REDIRECT_URL,
        metadata: {
          lago_customer_id: customer.id,
          lago_organization_id: customer.organization_id
        }
      )
      result.checkout_url = checkout_configuration["purchase_url"]
      replace_setup_link(checkout_configuration["id"])

      if send_webhook
        SendWebhookJob.perform_later("customer.checkout_url_generated", customer, checkout_url: result.checkout_url)
      end

      result
    rescue LagoHttpClient::HttpError => e
      deliver_error_webhook(e)
      result.third_party_failure!(third_party: "Whop", error_code: e.error_code, error_message: e.error_body)
    end

    # The saved method belongs to the member who completed the setup, which may differ from a member entered by hand.
    # A replayed or older setup of a method Lago already knows changes nothing.
    def attach_payment_method(whop_customer, member_id:, payment_method_id:, payment_instrument: nil)
      @whop_customer = whop_customer

      newly_connected = whop_customer.with_lock do
        next false if whop_customer.payment_methods.with_discarded.exists?(provider_method_id: payment_method_id)

        was_connected = whop_customer.provider_customer_id?
        discard_payment_methods if was_connected && whop_customer.provider_customer_id != member_id
        whop_customer.update!(provider_customer_id: member_id)

        result.payment_method = PaymentMethods::FindOrCreateFromProviderService.call!(
          customer:,
          payment_provider_customer: whop_customer,
          provider_method_id: payment_method_id,
          params: {
            provider_payment_methods: [payment_instrument&.dig("payment_method_type") || "card"],
            details: card_details(payment_instrument)
          },
          set_as_default: true
        ).payment_method

        !was_connected
      end

      SendWebhookJob.perform_later("customer.payment_provider_created", customer) if newly_connected

      result.whop_customer = whop_customer
      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    def latest_payment_method
      client.latest_payment_method(member_id: whop_customer.provider_customer_id)
    rescue LagoHttpClient::HttpError => e
      deliver_error_webhook(e)
      result.third_party_failure!(third_party: "Whop", error_code: e.error_code, error_message: e.error_body)
      nil
    end

    # A customer finishing an older link must not undo what the latest one, or a member entered since, set up.
    def replace_setup_link(checkout_configuration_id)
      previous_id = whop_customer.setup_checkout_configuration_id
      whop_customer.update!(setup_checkout_configuration_id: checkout_configuration_id)
      client.delete_checkout_configuration(previous_id) if previous_id.present?
    rescue LagoHttpClient::HttpError
      nil
    end

    # Methods of another member cannot be charged under this one.
    def discard_payment_methods
      whop_customer.payment_methods.find_each { |payment_method| PaymentMethods::DestroyService.call!(payment_method:) }
    end

    def card_details(payment_instrument)
      card = payment_instrument&.dig("card")
      return unless card

      PaymentMethods::CardDetails.new(
        type: "card",
        last4: card["last4"],
        brand: card["brand"],
        expiration_month: card["exp_month"],
        expiration_year: card["exp_year"],
        card_holder_name: nil,
        issuer: nil
      ).to_h
    end

    def whop_payment_provider
      @whop_payment_provider ||= connection_payment_provider(whop_customer)
    end

    def client
      @client ||= PaymentProviders::Whop::Client.new(whop_payment_provider)
    end

    def deliver_error_webhook(http_error)
      SendWebhookJob.perform_later(
        "customer.payment_provider_error",
        customer,
        provider_error: {
          message: http_error.error_body,
          error_code: http_error.error_code
        }
      )
    end
  end
end
