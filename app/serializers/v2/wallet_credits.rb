# frozen_string_literal: true

module V2
  module WalletCredits
    private

    # A plain decimal with the currency's precision, whatever the locale.
    def credits(cents, currency) = Money.from_cents(cents, currency).format(symbol: false, thousands_separator: "", decimal_mark: ".", ignore_defaults: true)
  end
end
