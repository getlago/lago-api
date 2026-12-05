# frozen_string_literal: true

module Wallets
  # With top_prio_wallet_stamping, a targeted fee is paid by the wallet with its target code first,
  # then by the other wallets in the order they are given (Wallet.in_application_order). Shared by
  # both wallet allocators so they cannot drift.
  module TargetFirstOrder
    def self.call(wallets, target_code)
      target = target(wallets, target_code)

      if target
        [target, *wallets.reject { it.equal?(target) }]
      else
        wallets
      end
    end

    def self.target(wallets, target_code)
      wallets.find { it.code == target_code } if target_code.present?
    end
  end
end
