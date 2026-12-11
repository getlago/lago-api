# frozen_string_literal: true

module WalletStamps
  # Runs the block under the customer's :wallet_stamp lock when wallet codes can be stamped for the customer: the
  # organization has the flag, or the customer has stamps for a wallet code, which outlive the flag. The nil-code rows
  # written when the flag is turned off stamp no wallet. The block receives whether stamped codes can exist; when they
  # can't, no lock is taken and there is nothing to check.
  module CodeLock
    def self.call(customer:)
      return Customers::LockService.call!(customer:, scope: :wallet_stamp) { yield(true) }.value if flagged?(customer)
      return yield(false) unless WalletStamp.where(customer_id: customer.id).where.not(wallet_code: nil).exists?

      Customers::LockService.call!(customer:, scope: :wallet_stamp) { yield(true) }.value
    end

    def self.flagged?(customer)
      customer.organization.feature_flag_enabled?(:top_prio_wallet_stamping)
    end
  end
end
