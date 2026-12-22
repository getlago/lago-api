# frozen_string_literal: true

module PaymentRequests
  module Payments
    class MoneyhashService < BaseService
      include TypedResults

      RESULTS = {
        create: BaseResult[:payable, :payment, :payable_payment_status],
        update_payment_status: BaseResult[:payment, :payable]
      }.freeze

      private

      def create(payable)
        @payable = payable
        result.payable = payable
        return result if moneyhash_payment_provider.blank?
        return result.not_found_failure!(resource: "moneyhash_customer") if moneyhash_customer&.provider_customer_id.blank?
        return result.not_found_failure!(resource: "payment_method") if moneyhash_payment_method_id.nil?
        return result unless should_process_payment?

        unless payable.total_amount_cents.positive?
          update_payable_payment_status(payment_status: :succeeded)
          return result
        end

        payable.increment_payment_attempts!

        moneyhash_result = create_moneyhash_payment
        return result unless moneyhash_result

        result.payment = record_payment(
          provider_payment_id: moneyhash_result.dig("data", "id"),
          status: moneyhash_result.dig("data", "status")
        )
        result.payable_payment_status = result.payment&.payable_payment_status
        result
      end

      def update_payment_status(organization_id:, provider_payment_id:, status:, amount_cents: nil, metadata: {})
        requests = PaymentRequest.where(organization_id:)
        @payable = requests.joins(:payments).find_by(payments: {provider_payment_id:}) ||
          requests.find_by(id: metadata&.dig("lago_payable_id"))
        return result.not_found_failure!(resource: "payment_request") unless payable

        result.payable = payable
        result.payment = record_payment(provider_payment_id:, status:, from_webhook: true)
        PaymentRequestMailer.with(payment_request: payable).requested.deliver_later if payable.payment_failed?
        result
      rescue BaseService::FailedResult => e
        PaymentRequestMailer.with(payment_request: payable).requested.deliver_later if payable.payment_failed?
        result.fail_with_error!(e)
      end

      attr_reader :payable

      delegate :organization, :customer, to: :payable

      # The intent and transaction callbacks can report the same payment at the same time.
      def record_payment(provider_payment_id:, status:, from_webhook: false)
        payable.with_lock do
          payment = payable.payments.find_by(provider_payment_id:)
          next payment if payable.payment_succeeded?

          payable.increment_payment_attempts! if from_webhook && !payment
          payment ||= build_payment(provider_payment_id:)
          provider = payment.payment_provider
          payment_status = provider.payable_payment_status(status)
          payment.update!(status: provider.determine_payment_status(status), payable_payment_status: payment_status)

          processing = payment.status == "processing"
          update_payable_payment_status(payment_status:, processing:)
          update_invoices_payment_status(payment_status:, processing:, payment_refused: payment.provider_refused?(provider_status: status))

          if payment_status == "succeeded"
            SendWebhookJob.perform_after_commit("payment.succeeded", payment)
            PaymentReceipts::CreateJob.perform_after_commit(payment) if organization.issue_receipts_enabled?
          end

          payment
        end
      end

      def build_payment(provider_payment_id:)
        Payment.new(
          organization_id: payable.organization_id,
          payable:,
          customer:,
          payment_provider: moneyhash_payment_provider,
          payment_provider_customer_id: moneyhash_customer.id,
          amount_cents: payable.total_amount_cents,
          amount_currency: payable.currency&.upcase,
          provider_payment_id:
        )
      end

      def moneyhash_payment_method_id
        default_payment_method&.provider_method_id || moneyhash_customer.payment_method_id
      end

      # With multi_connection, the default among the methods of the request's connection.
      def default_payment_method
        if payable.organization.feature_flag_enabled?(:multi_connection)
          moneyhash_customer.payment_methods.find_by(is_default: true)
        else
          customer.default_payment_method
        end
      end

      def should_process_payment?
        return false if payable.payment_succeeded?
        return false if moneyhash_payment_provider.blank?

        !!moneyhash_customer&.provider_customer_id
      end

      def client
        @client || LagoHttpClient::Client.new("#{::PaymentProviders::MoneyhashProvider.api_base_url}/api/v1.1/payments/intent/")
      end

      def headers
        {
          "Content-Type" => "application/json",
          "x-Api-Key" => moneyhash_payment_provider.api_key
        }
      end

      def moneyhash_payment_provider
        @moneyhash_payment_provider ||= payable.payment_provider
      end

      def moneyhash_customer
        @moneyhash_customer ||= payable.payment_provider_customer
      end

      def create_moneyhash_payment
        payment_params = {
          amount: Money.from_cents(payable.total_amount_cents, payable.currency).to_f,
          amount_currency: payable.currency.upcase,
          flow_id: moneyhash_payment_provider.flow_id,
          billing_data: moneyhash_customer.mh_billing_data,
          customer: moneyhash_customer.provider_customer_id,
          webhook_url: moneyhash_payment_provider.webhook_end_point,
          merchant_initiated: true,
          payment_type: "UNSCHEDULED",
          card_token: moneyhash_payment_method_id,
          recurring_data: {
            agreement_id: customer.id
          },
          custom_fields: {
            # plan/subscription
            lago_plan_id: payable&.invoices&.first&.subscriptions&.first&.plan_id.to_s,
            lago_subscription_external_id: payable&.invoices&.first&.subscriptions&.first&.external_id.to_s,
            # payable
            lago_payable_id: payable.id,
            lago_payable_type: payable.class.name,
            # mit flag
            lago_mit: true,
            # service
            lago_mh_service: "PaymentRequests::Payments::MoneyhashService",
            # request
            lago_request: "create_payment_request"
          }
        }

        payment_params[:custom_fields].merge!(moneyhash_customer.mh_custom_fields)

        response = client.post_with_response(payment_params, headers)
        JSON.parse(response.body)
      rescue LagoHttpClient::HttpError => e
        deliver_error_webhook(e)
        update_payable_payment_status(payment_status: :failed, deliver_webhook: false)
        nil
      end

      def update_payable_payment_status(payment_status:, deliver_webhook: true, processing: false)
        UpdateService.call(
          payable: result.payable,
          params: {
            payment_status:,
            ready_for_payment_processing: !processing && payment_status.to_sym != :succeeded
          },
          webhook_notification: deliver_webhook
        ).raise_if_error!
      end

      def update_invoices_payment_status(payment_status:, payment_refused:, deliver_webhook: true, processing: false)
        result.payable.invoices.each do |invoice|
          next if invoice.payment_succeeded? && payment_status.to_sym != :succeeded

          Invoices::UpdateService.call(
            provider_update: true,
            payment_refused:,
            invoice: invoice,
            params: {
              payment_status:,
              ready_for_payment_processing: !processing && payment_status.to_sym != :succeeded
            },
            webhook_notification: deliver_webhook
          ).raise_if_error!
        end
      end

      def deliver_error_webhook(moneyhash_error)
        DeliverErrorWebhookService.call_async(payable, {
          provider_customer_id: moneyhash_customer.provider_customer_id,
          provider_error: {
            message: moneyhash_error.message,
            error_code: moneyhash_error.error_code
          }
        })
      end
    end
  end
end
