# frozen_string_literal: true

module PaymentProviderCustomers
  class BaseCustomer < ApplicationRecord
    include PaperTrailTraceable
    include SettingsStorable
    include Discard::Model

    MANUAL_CODE = "lago_manual"

    CONNECTION_STATUSES = {
      not_connected: "not_connected",
      manual: "manual",
      connected: "connected"
    }.freeze

    self.discard_column = :deleted_at

    self.table_name = "payment_provider_customers"

    settings_accessors :provider_mandate_id, :sync_with_provider

    belongs_to :customer
    belongs_to :payment_provider, optional: true, class_name: "PaymentProviders::BaseProvider"
    belongs_to :organization

    has_many :payments
    has_many :payment_methods, foreign_key: :payment_provider_customer_id
    has_many :refunds, foreign_key: :payment_provider_customer_id
    has_many :billing_object_connections, foreign_key: :payment_provider_customer_id, dependent: :destroy

    default_scope -> { kept }

    scope :by_code, ->(code) { where(code:) }
    scope :by_provider_id_from_organization, ->(organization_id, provider_id) do
      joins(:customer)
        .where(customers: {organization_id: organization_id})
        .where(provider_customer_id: provider_id)
    end

    validates :customer_id, uniqueness: {conditions: -> { where(deleted_at: nil) }, scope: :type}
    validates :code, uniqueness: {conditions: -> { where(deleted_at: nil) }, scope: :customer_id}, allow_nil: true
    validate :validate_code_is_not_reserved

    before_validation :set_code

    def self.find_connection(customer:, payment_provider_id:)
      if customer.organization.feature_flag_enabled?(:multi_connection)
        find_by(customer_id: customer.id, payment_provider_id:)
      else
        find_by(customer_id: customer.id)
      end
    end

    def provider_payment_methods
      nil
    end

    def require_provider_payment_id?
      true
    end

    def legacy_provider_method_id
      get_from_settings("payment_method_id") || get_from_settings("provider_mandate_id")
    end

    # A manual payment row is the reserved null-provider connection (no payment provider) coded "lago_manual".
    def manual?
      payment_provider_id.nil? && code == MANUAL_CODE
    end

    private

    # A connection's code defaults to its payment provider's code when none is provided.
    def set_code
      self.code ||= payment_provider&.code
    end

    # The "lago_manual" code is reserved for the null-provider manual connection; a provider-backed
    # connection cannot use it.
    def validate_code_is_not_reserved
      return unless code == MANUAL_CODE
      return if manual?

      errors.add(:code, "value_is_reserved")
    end
  end
end

# == Schema Information
#
# Table name: payment_provider_customers
# Database name: primary
#
#  id                   :uuid             not null, primary key
#  code                 :string
#  deleted_at           :datetime
#  is_default           :boolean          default(FALSE), not null
#  settings             :jsonb            not null
#  type                 :string           not null
#  created_at           :datetime         not null
#  updated_at           :datetime         not null
#  customer_id          :uuid             not null
#  organization_id      :uuid             not null
#  payment_provider_id  :uuid
#  provider_customer_id :string
#
# Indexes
#
#  index_payment_provider_customers_on_customer_id           (customer_id)
#  index_payment_provider_customers_on_customer_id_and_code  (customer_id,code) UNIQUE WHERE (deleted_at IS NULL)
#  index_payment_provider_customers_on_customer_id_and_type  (customer_id,type) UNIQUE WHERE (deleted_at IS NULL)
#  index_payment_provider_customers_on_customer_id_default   (customer_id) UNIQUE WHERE (is_default AND (deleted_at IS NULL))
#  index_payment_provider_customers_on_organization_id       (organization_id)
#  index_payment_provider_customers_on_payment_provider_id   (payment_provider_id)
#  index_payment_provider_customers_on_provider_customer_id  (provider_customer_id)
#
# Foreign Keys
#
#  fk_rails_...  (customer_id => customers.id)
#  fk_rails_...  (organization_id => organizations.id)
#  fk_rails_...  (payment_provider_id => payment_providers.id)
#
