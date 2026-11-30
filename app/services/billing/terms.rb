# frozen_string_literal: true

module Billing
  class Terms < Data.define(:timing, :prorated, :billing_scope, :regroups_paid_fees)
    TIMINGS = %i[advance arrears].freeze

    def initialize(timing:, prorated:, billing_scope: ContractRateCard::BILLING_SCOPES.fetch(:cycle), regroups_paid_fees: false)
      timing = timing.to_sym if timing.respond_to?(:to_sym)
      billing_scope = ContractRateCard::BILLING_SCOPES.fetch(billing_scope, billing_scope)

      raise ArgumentError, "unknown billing timing #{timing.inspect}, expected one of #{TIMINGS.join(", ")}" unless TIMINGS.include?(timing)
      raise ArgumentError, "prorated must be true or false, got #{prorated.inspect}" unless [true, false].include?(prorated)
      unless ContractRateCard::BILLING_SCOPES.value?(billing_scope)
        raise ArgumentError, "unknown billing scope #{billing_scope.inspect}"
      end
      unless [true, false].include?(regroups_paid_fees)
        raise ArgumentError, "regroups_paid_fees must be true or false, got #{regroups_paid_fees.inspect}"
      end

      super
    end

    def cycle_scope?
      billing_scope == ContractRateCard::BILLING_SCOPES.fetch(:cycle)
    end

    # Grouping moves the obligation, not the slice-based pricing anchor below.
    def obligation_billing_at_for(window:, segments:)
      if regroups_paid_fees || timing == :arrears
        window.ended_at
      else
        segments.first.started_at
      end
    end

    # Which end of a window the pricing terms use as their anchor.
    #
    # @param window [#started_at, #ended_at] a cycle, or a slice of one
    # @return [Time] the start in advance, the end in arrears
    def pricing_anchor_for(window)
      if timing == :advance
        window.started_at
      else
        window.ended_at
      end
    end
  end
end
