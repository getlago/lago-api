# frozen_string_literal: true

module X402
  class Connection < ApplicationRecord
    include Discard::Model
    include SecretsStorable

    FACILITATORS = {coinbase_cdp: "coinbase_cdp"}.freeze
    ASSETS = {usdc: "usdc"}.freeze
    PAYOUT_FAMILIES = {"evm" => :evm, "svm" => :svm}.freeze
    MAX_ALLOWED_ORIGINS = 10

    self.discard_column = :deleted_at

    enum :facilitator, FACILITATORS, validate: true
    enum :asset, ASSETS, validate: true

    secrets_accessors :cdp_api_key_id, :cdp_api_key_secret

    belongs_to :organization
    has_many :settlements, class_name: "X402::Settlement", foreign_key: :x402_connection_id, inverse_of: :x402_connection

    default_scope -> { kept }

    validates :code, presence: true, uniqueness: {conditions: -> { where(deleted_at: nil) }, scope: :organization_id}
    validates :name, :networks, :cdp_api_key_id, :cdp_api_key_secret, presence: true
    validates :auto_create_customers, inclusion: {in: [true, false]}
    validate :validate_networks
    validate :validate_payout_addresses
    validate :validate_allowed_origins

    before_validation :normalize_payout_addresses
    before_validation :normalize_allowed_origins

    def validation_error_messages
      family_errors = errors.where(:payout_addresses).select { |error| error.options.key?(:family) }

      if family_errors.any?
        errors.to_hash.merge(payout_addresses: family_errors.group_by { |error| error.options[:family] }.transform_values { |grouped| grouped.map(&:message) })
      else
        errors.to_hash
      end
    end

    def environment_enabled?
      known_networks.all? { |network| X402::Network.environment(network) == enabled_environment }
    end

    def mainnet?
      known_networks.any? { |network| X402::Network.environment(network) == :mainnet }
    end

    private

    def known_networks
      Array(networks).select { |network| X402::Network::NETWORKS.key?(network) }
    end

    # A sandbox mirrors its production's feature flags, but must never settle real money.
    def enabled_environment
      if organization.sandbox? || !organization.feature_flag_enabled?(:x402_mainnet)
        :testnet
      else
        :mainnet
      end
    end

    def stored_on_mainnet?
      Array(networks_in_database).any? { |network| X402::Network::NETWORKS[network] == :mainnet }
    end

    def normalize_payout_addresses
      if payout_addresses.is_a?(Hash) && payout_addresses.key?("evm")
        self.payout_addresses = payout_addresses.merge("evm" => X402::Network.normalize_address(payout_addresses["evm"], family: :evm))
      end
    end

    def normalize_allowed_origins
      if allowed_origins.is_a?(Array)
        self.allowed_origins = allowed_origins.map { |origin| X402::Origin.normalize(origin) || origin }.uniq
      end
    end

    def validate_allowed_origins
      origins = Array(allowed_origins)

      errors.add(:allowed_origins, :blank) if origins.empty?

      if origins.any? { |origin| !(origin.is_a?(String) && X402::Origin.normalize(origin) == origin) }
        errors.add(:allowed_origins, :invalid_format)
      end

      if origins.size > MAX_ALLOWED_ORIGINS
        errors.add(:allowed_origins, :too_long)
      end
    end

    def validate_networks
      if known_networks.size < Array(networks).size
        errors.add(:networks, :invalid)
      end

      environments = known_networks.map { |network| X402::Network.environment(network) }.uniq

      if environments.size > 1
        errors.add(:networks, :mixed_environments)
      elsif organization && !environment_enabled?
        errors.add(:networks, :environment_not_enabled)
      elsif environments == [:testnet] && stored_on_mainnet?
        errors.add(:networks, :mainnet_not_downgradable)
      end
    end

    def validate_payout_addresses
      if payout_addresses.is_a?(Hash) && payout_addresses.keys.all? { |key| PAYOUT_FAMILIES.key?(key) }
        payout_addresses.each do |key, address|
          family = PAYOUT_FAMILIES.fetch(key)
          error = payout_address_error(family, address)
          errors.add(:payout_addresses, error, family:) if error
        end
        missing_families.each { |family| errors.add(:payout_addresses, :blank, family:) }
      else
        errors.add(:payout_addresses, :invalid)
      end
    end

    def payout_address_error(family, address)
      if X402::Network.valid_address?(address, family:)
        nil
      elsif family == :evm && X402::Network::EVM_ADDRESS.match?(address.to_s)
        :invalid_checksum
      else
        :invalid_format
      end
    end

    def missing_families
      known_networks
        .map { |network| X402::Network.family_of_network(network) }
        .uniq
        .reject { |family| payout_addresses.key?(family.to_s) }
    end
  end
end

# == Schema Information
#
# Table name: x402_connections
# Database name: primary
#
#  id                    :uuid             not null, primary key
#  allowed_origins       :string           default([]), not null, is an Array
#  asset                 :enum             default("usdc"), not null
#  auto_create_customers :boolean          default(TRUE), not null
#  code                  :string           not null
#  deleted_at            :datetime
#  facilitator           :enum             default("coinbase_cdp"), not null
#  name                  :string           not null
#  networks              :string           default([]), not null, is an Array
#  payout_addresses      :jsonb            not null
#  secrets               :string           not null
#  created_at            :datetime         not null
#  updated_at            :datetime         not null
#  organization_id       :uuid             not null
#
# Indexes
#
#  index_x402_connections_on_organization_id           (organization_id)
#  index_x402_connections_on_organization_id_and_code  (organization_id,code) UNIQUE WHERE (deleted_at IS NULL)
#
# Foreign Keys
#
#  fk_rails_...  (organization_id => organizations.id)
#
