# frozen_string_literal: true

module WalletStamps
  # Runs the block under the customer's :wallet_stamp lock when wallet codes can be stamped for the customer: the
  # organization has the flag, or the customer has stamps, which outlive the flag. The block receives whether stamped
  # codes can exist; when they can't, no lock is taken and there is nothing to check.
  module CodeLock
    def self.call(customer:)
      return Customers::LockService.call!(customer:, scope: :wallet_stamp) { yield(true) }.value if flagged?(customer)
      return yield(false) unless WalletStamp.exists?(customer_id: customer.id)

      Customers::LockService.call!(customer:, scope: :wallet_stamp) { yield(true) }.value
    end

    def self.flagged?(customer)
      customer.organization.feature_flag_enabled?(:top_prio_wallet_stamping)
    end
  end
end
