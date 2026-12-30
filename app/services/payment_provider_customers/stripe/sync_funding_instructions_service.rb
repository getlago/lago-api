# frozen_string_literal: true

module PaymentProviderCustomers
  module Stripe
    class SyncFundingInstructionsService < BaseService
      Result = BaseResult[:funding_instructions]

      BANK_TRANSFER_TYPES = {
        "usd" => "us_bank_transfer",
        "gbp" => "gb_bank_transfer",
        "jpy" => "jp_bank_transfer",
        "mxn" => "mx_bank_transfer"
      }.freeze

      def self.section_code(customer) = "funding_instructions_#{customer.id}"

      def self.supported_currency?(currency) = currency == "eur" || BANK_TRANSFER_TYPES.key?(currency)

      # The customer country when Stripe supports it for EU bank transfers, else the billing entity country
      def self.eu_bank_transfer_country(customer)
        [customer.country, customer.billing_entity.country].map { it&.upcase }
          .find { PaymentProviders::StripeProvider::SUPPORTED_EU_BANK_TRANSFER_COUNTRIES.include?(it) }
      end

      def initialize(stripe_customer)
        @stripe_customer = stripe_customer
        super
      end

      def call
        return result unless eligible_for_funding_instructions?
        funding_instructions = fetch_funding_instructions
        create_invoice_section_with_funding_info(funding_instructions)
        result
      rescue ::Stripe::StripeError => e
        result.service_failure!(code: "stripe_error", message: e.message)
      end

      private

      attr_reader :stripe_customer
      delegate :customer, to: :stripe_customer

      def create_invoice_section_with_funding_info(funding_instructions)
        # The payment methods can change during the Stripe call: re-read them under the lock the detach takes.
        ::Customers::LockService.call!(customer:, scope: :funding_instructions) do
          stripe_customer.reload
          next unless stripe_customer.customer_balance?

          section = find_or_create_invoice_section(funding_instructions)
          next unless section

          section_ids = customer.selected_invoice_custom_sections.ids | [section.id]
          Customers::ManageInvoiceCustomSectionsService.call(
            customer: customer,
            skip_invoice_custom_sections: false,
            section_ids: section_ids
          )
        end
      end

      def find_or_create_invoice_section(funding_instructions)
        existing_section = customer.organization.system_generated_invoice_custom_sections.find_by(code: funding_instructions_code)
        return existing_section if existing_section

        formatted_details = InvoiceCustomSections::FundingInstructionsFormatterService.call(
          funding_data: funding_instructions.bank_transfer.to_hash,
          locale: preferred_locale
        ).details

        created = InvoiceCustomSections::CreateService.call(
          organization: customer.organization,
          create_params: {
            code: funding_instructions_code,
            name: "Funding Instructions",
            display_name: I18n.t("invoice.pay_with_bank_transfer", locale: preferred_locale),
            details: formatted_details,
            section_type: :system_generated
          }
        )

        created.invoice_custom_section
      end

      def fetch_funding_instructions
        ::Stripe::Customer.create_funding_instructions(
          stripe_customer.provider_customer_id,
          {
            funding_type: "bank_transfer",
            bank_transfer: funding_type_payload,
            currency: customer_currency
          },
          {api_key: stripe_api_key}
        )
      end

      def funding_type_payload
        return eu_bank_transfer_payload if customer_currency == "eur"

        type = BANK_TRANSFER_TYPES[customer_currency]
        {type:} if type
      end

      def eu_bank_transfer_payload
        country = self.class.eu_bank_transfer_country(customer)
        unless country
          result.service_failure!(
            code: "missing_country",
            message: "No country found for customer or organization supported for EU bank transfer payload"
          ).raise_if_error!
        end

        {
          type: "eu_bank_transfer",
          eu_bank_transfer: {country: country}
        }
      end

      def customer_currency
        currency = customer.currency || customer.organization.default_currency
        currency.downcase
      end

      def funding_instructions_code
        self.class.section_code(customer)
      end

      def preferred_locale
        customer.preferred_document_locale
      end

      def stripe_api_key
        stripe_customer.payment_provider.secret_key
      end

      def eligible_for_funding_instructions?
        stripe_customer.provider_customer_id.present? &&
          stripe_customer.customer_balance? &&
          !customer.system_generated_invoice_custom_sections.exists?(code: funding_instructions_code)
      end
    end
  end
end
