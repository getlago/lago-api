# frozen_string_literal: true

module Customers
  # Records that a tax provider refused the customer's address. `address` is the one sent to the provider.
  class RecordAddressTaxErrorService < BaseService
    Result = BaseResult[:error_detail]

    def initialize(customer:, address:, error:, message:)
      @customer = customer
      @address = address
      @error = error
      @message = message

      super
    end

    def call
      # An address edit deletes the tax errors, so a refusal of the address it replaced would never be deleted.
      customer.with_lock("FOR NO KEY UPDATE") do
        next if customer.slice(*Customer::ADDRESS_FIELDS) != address

        result.error_detail = create_error_detail
      end

      result
    end

    private

    attr_reader :customer, :address, :error, :message

    def create_error_detail
      ErrorDetails::CreateService.call!(
        owner: customer,
        organization: customer.organization,
        params: {
          error_code: :tax_error,
          details: {
            tax_error: message,
            backtrace: error.backtrace,
            error: error.inspect.to_json
          }.compact
        }
      ).error_details
    end
  end
end
