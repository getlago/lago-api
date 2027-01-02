# frozen_string_literal: true

module PaymentProviderCustomers
  class CheckoutComService < BaseService
    include Customers::PaymentProviderFinder
    include TypedResults

    RESULTS = {
      create: BaseResult[:checkout_com_customer],
      update: BaseResult,
      generate_checkout_url: BaseResult,
      update_payment_method: BaseResult[:checkout_com_customer, :payment_method],
      delete_payment_method: BaseResult[:checkout_com_customer]
    }.freeze

    private

    def create(checkout_com_customer)
      @checkout_com_customer = checkout_com_customer
      result.checkout_com_customer = checkout_com_customer
      return result if checkout_com_customer.provider_customer_id?
      return result unless customer.email.present? && checkout_com_payment_provider

      checkout_com_customer.update!(provider_customer_id: create_provider_customer_id)
      deliver_success_webhook
      result
    rescue LagoHttpClient::HttpError => e
      deliver_error_webhook(e)
      result.third_party_failure!(third_party: "Checkout.com", error_code: e.error_code, error_message: e.error_body)
    end

    def update(checkout_com_customer)
      @checkout_com_customer = checkout_com_customer
      result
    end

    # Cards are stored during the first hosted invoice payment, which is
    # requested as a recurring payment; there is no standalone setup page.
    def generate_checkout_url(checkout_com_customer, send_webhook: true)
      @checkout_com_customer = checkout_com_customer
      result.not_allowed_failure!(code: "feature_not_supported")
    end

    def update_payment_method(checkout_com_customer:, provider_method_id:, provider_payment_id: nil, card_details: {})
      @checkout_com_customer = checkout_com_customer
      result.checkout_com_customer = checkout_com_customer
      return result if provider_method_id.blank?

      find_or_create_result = PaymentMethods::FindOrCreateFromProviderService.call(
        customer:,
        payment_provider_customer: checkout_com_customer,
        provider_method_id:,
        params: {provider_payment_methods: ["card"]},
        set_as_default: true
      )
      result.payment_method = find_or_create_result.payment_method

      if card_details.present? && result.payment_method.present?
        PaymentMethods::UpdateDetailsService.call(payment_method: result.payment_method, insert: card_details)
      end

      if provider_payment_id.present?
        checkout_com_customer.previous_payment_id = provider_payment_id
        checkout_com_customer.save!
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    def delete_payment_method(checkout_com_customer:, provider_method_id:)
      @checkout_com_customer = checkout_com_customer
      result.checkout_com_customer = checkout_com_customer

      payment_method = customer.payment_methods.find_by(provider_method_id:)
      PaymentMethods::DestroyService.call(payment_method:) if payment_method

      result
    end

    attr_accessor :checkout_com_customer

    delegate :customer, to: :checkout_com_customer

    def checkout_com_payment_provider
      @checkout_com_payment_provider ||= payment_provider(customer)
    end

    def api_client
      @api_client ||= ::PaymentProviders::CheckoutCom::ApiClient.new(checkout_com_payment_provider)
    end

    def create_provider_customer_id
      response = api_client.post("/customers", {
        email: customer.email,
        name: customer.name.presence,
        metadata: {lago_customer_id: customer.id, lago_organization_id: customer.organization_id}
      })
      response["id"]
    rescue LagoHttpClient::HttpError => e
      # The email already belongs to a Checkout.com customer: reuse it.
      raise unless e.error_body.to_s.include?("customer_email_already_exists")

      api_client.get("/customers/#{URI.encode_www_form_component(customer.email)}")["id"]
    end

    def deliver_success_webhook
      SendWebhookJob.perform_later("customer.payment_provider_created", customer)
    end

    def deliver_error_webhook(error)
      SendWebhookJob.perform_later(
        "customer.payment_provider_error",
        customer,
        provider_error: {message: error.error_body, error_code: error.error_code}
      )
    end
  end
end
