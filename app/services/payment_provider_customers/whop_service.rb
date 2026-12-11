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

    # A customer connected to an existing Whop member takes its most recent usable method.
    def create(whop_customer)
      @whop_customer = whop_customer
      result.whop_customer = whop_customer
      return result.not_found_failure!(resource: "whop_payment_provider") unless whop_payment_provider

      latest = latest_payment_method if whop_customer.provider_customer_id?
      return result if result.failure?

      return result unless latest

      attach_payment_method(whop_customer, member_id: whop_customer.provider_customer_id, payment_method_id: latest["id"],
        payment_instrument: {"payment_method_type" => latest["payment_method_type"]})
    end

    def update(whop_customer)
      @whop_customer = whop_customer
      result
    end

    # Customers are connected through an existing Whop member until the setup checkout arrives.
    def generate_checkout_url(whop_customer, send_webhook: true)
      @whop_customer = whop_customer
      result.forbidden_failure!(code: "feature_not_supported")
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
      @whop_payment_provider ||= payment_provider(customer)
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
