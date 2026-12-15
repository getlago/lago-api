# frozen_string_literal: true

module WalletStamps
  module Readjustments
    # The transaction ids of the rows a readjustment writes, derived from the id of the original event.
    # The writer that builds them and the reader and plan that recognise them share these.
    module ReadjustmentIds
      REVERSAL_SUFFIX = "-wallet-readjustment-reversal"
      REPLACEMENT_SUFFIX = "-wallet-readjustment-replacement"
      MARKER = "-wallet-readjustment-"

      LIKE_PATTERN = "%#{MARKER}%"
      SUFFIX_REGEX = "#{MARKER}(reversal|replacement)$"

      def self.reversal(transaction_id) = "#{transaction_id}#{REVERSAL_SUFFIX}"

      def self.replacement(transaction_id) = "#{transaction_id}#{REPLACEMENT_SUFFIX}"

      def self.original(transaction_id)
        transaction_id.delete_suffix(REVERSAL_SUFFIX).delete_suffix(REPLACEMENT_SUFFIX)
      end
    end
  end
end
