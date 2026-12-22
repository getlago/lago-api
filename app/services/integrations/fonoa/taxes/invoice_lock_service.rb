# frozen_string_literal: true

module Integrations
  module Fonoa
    module Taxes
      # Serializes every Fonoa sync of one invoice: the calculation at finalization and the commit (the revert later).
      # It holds no transaction, so no database transaction stays open during the HTTP calls.
      class InvoiceLockService < BaseLockService
        def initialize(invoice:, timeout_seconds: ACQUIRE_LOCK_TIMEOUT, transaction: false)
          @invoice = invoice

          super(timeout_seconds:, transaction:)
        end

        private

        attr_reader :invoice

        def lock_owner
          Invoice
        end

        def lock_key
          "fonoa-invoice-#{invoice.id}"
        end
      end
    end
  end
end
