# frozen_string_literal: true

module PaymentRequests
  class CreateService < BaseService
    Result = BaseResult[:payment_request, :payment_method]

    def initialize(organization:, params:, dunning_campaign: nil)
      @organization = organization
      @params = params
      @dunning_campaign = dunning_campaign

      super
    end

    def call
      check_preconditions
      return result if result.error

      payment_request = ActiveRecord::Base.transaction do
        request = customer.payment_requests.create!(
          organization:,
          dunning_campaign:,
          amount_cents: total_amount_cents,
          amount_currency: currency,
          email:
        )

        invoices.each do |invoice|
          PaymentRequest::AppliedInvoice.create!(
            payment_request: request,
            invoice: invoice,
            organization_id: invoice.organization_id
          )
        end

        request
      end

      after_commit do
        SendWebhookJob.perform_later("payment_request.created", payment_request)
        Utils::ActivityLog.produce(payment_request, "payment_request.created")

        payment_result = PaymentRequests::Payments::CreateService.call_async(payable: payment_request, payment_method_params:)
        PaymentRequestMailer.with(payment_request:).requested.deliver_later unless payment_result.success?
      end

      result.payment_request = payment_request

      result
    end

    private

    attr_reader :organization, :params, :dunning_campaign

    def total_amount_cents
      invoices.sum("total_amount_cents - total_paid_amount_cents") -
        CreditNote.finalized.where(invoice_id: invoices.select(:id)).sum(:offset_amount_cents)
    end

    def check_preconditions
      # NOTE: Prevent creation of payment request if:
      # - the organization is not premium
      # - the organization is deactivated
      # - the customer does not exist
      # - there are no invoices
      # - the invoices are not overdue
      # - the invoices have different currencies
      # - the invoices have different billing entities
      # - the invoices are collected through different payment connections (multi_connection)
      # - the invoices are not ready for payment processing
      # - the invoices sync to different accounting connections
      # - the requested payment method is invalid

      return result.forbidden_failure! unless License.premium?
      return result.forbidden_failure!(code: "organization_deactivated") if organization.billing_paused?
      return result.not_found_failure!(resource: "customer") unless customer
      return result.not_found_failure!(resource: "invoice") if invoices.empty?

      if invoices.exists?(payment_overdue: false)
        return result.not_allowed_failure!(code: "invoices_not_overdue")
      end

      if invoices.pluck(:currency).uniq.size > 1
        return result.not_allowed_failure!(code: "invoices_have_different_currencies")
      end

      if invoices.pluck(:billing_entity_id).uniq.size > 1
        return result.not_allowed_failure!(code: "invoices_have_different_billing_entities")
      end

      # A payment request is collected through one payment connection (PaymentRequest#payment_provider_customer).
      if different_payment_connections?
        return result.forbidden_failure!(code: "invoices_have_different_payment_connections")
      end

      if invoices.exists?(ready_for_payment_processing: false)
        return result.not_allowed_failure!(code: "invoices_not_ready_for_payment_processing")
      end

      if different_accounting_connections?
        return result.forbidden_failure!(code: "invoices_have_different_accounting_connections")
      end

      valid_payment_method?
    end

    # The payment of a request syncs to one accounting connection, while with multi_connection each invoice
    # syncs to its own.
    def different_accounting_connections?
      return false unless organization.feature_flag_enabled?(:multi_connection)

      invoices.includes(:organization, :customer, accounting_connection: :integration_customer)
        .map(&:accounting_integration_customer).uniq.size > 1
    end

    def different_payment_connections?
      return false unless organization.feature_flag_enabled?(:multi_connection)

      invoices.includes(:organization, payment_connection: :payment_provider_customer)
        .map { it.payment_provider_customer&.id }.uniq.size > 1
    end

    def valid_payment_method?
      result.payment_method = payment_method

      PaymentMethods::ValidateService.new(result, payment_method: payment_method_params).valid?
    end

    def customer
      @customer ||= organization.customers.find_by(external_id: params[:external_customer_id])
    end

    def invoices
      @invoices ||= customer.invoices.where.not(status: :deleted).where(id: params[:lago_invoice_ids])
    end

    def email
      @email ||= params[:email] || customer.email
    end

    def payment_method_params
      @payment_method_params ||= params[:payment_method]&.to_h || {}
    end

    def payment_method
      return @payment_method if defined?(@payment_method)
      return @payment_method = nil if payment_method_params[:payment_method_id].blank?

      @payment_method = payment_methods.find_by(id: payment_method_params[:payment_method_id])
    end

    # With multi_connection, the request is charged through the payment connection shared by its invoices
    # (checked by different_payment_connections?), which can only use its own methods.
    def payment_methods
      if organization.feature_flag_enabled?(:multi_connection)
        invoices.first.payment_provider_customer&.payment_methods || PaymentMethod.none
      else
        customer.payment_methods
      end
    end

    def currency
      @currency ||= invoices.first.currency
    end
  end
end
