# frozen_string_literal: true

module WalletStamps
  module Readjustments
    module Skip
      def self.log(customer, reason, **context)
        Rails.logger.info("[wallet_stamps] readjustment skipped reason=#{reason} customer_id=#{customer.id} #{context.map { |key, value| "#{key}=#{value}" }.join(" ")}".strip)

        {reason:, **context}
      end
    end
  end
end
