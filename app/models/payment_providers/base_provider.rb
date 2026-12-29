# frozen_string_literal: true

module PaymentProviders
  class BaseProvider < ApplicationRecord
    include PaperTrailTraceable
    include SecretsStorable
    include SettingsStorable
    include Discard::Model

    REFUSAL_STATUSES = [].freeze

    self.discard_column = :deleted_at

    self.table_name = "payment_providers"

    settings_accessors :webhook_secret, :success_redirect_url

    belongs_to :organization

    has_many :payment_provider_customers,
      dependent: :nullify,
      class_name: "PaymentProviderCustomers::BaseCustomer",
      foreign_key: :payment_provider_id

    has_many :customers, through: :payment_provider_customers
    has_many :payments, dependent: :nullify, foreign_key: :payment_provider_id
    has_many :payment_methods, dependent: :nullify, foreign_key: :payment_provider_id
    has_many :refunds, dependent: :nullify, foreign_key: :payment_provider_id

    default_scope -> { kept }

    validates :code, uniqueness: {conditions: -> { kept }, scope: :organization_id}
    validates :name, presence: true

    # Cancellations, expired links and chargebacks can fail a payment without a refusal.
    def refused_status?(status)
      self.class::REFUSAL_STATUSES.include?(status)
    end

    def determine_payment_status(payment_status)
      return :processing if self.class::PROCESSING_STATUSES.include?(payment_status)
      return :succeeded if self.class::SUCCESS_STATUSES.include?(payment_status)
      return :failed if self.class::FAILED_STATUSES.include?(payment_status)

      payment_status
    end

    def retriable_authentication_failure?(_error_code, payment: nil)
      false
    end

    # Whether its credentials are known to be test mode, the only ones a sandbox connects. False for a provider whose
    # test credentials cannot be told from live ones.
    def test_mode_credentials?
      false
    end
  end
end

# == Schema Information
#
# Table name: payment_providers
# Database name: primary
#
#  id              :uuid             not null, primary key
#  code            :string           not null
#  deleted_at      :datetime
#  name            :string           not null
#  secrets         :string
#  settings        :jsonb            not null
#  type            :string           not null
#  created_at      :datetime         not null
#  updated_at      :datetime         not null
#  organization_id :uuid             not null
#
# Indexes
#
#  index_payment_providers_on_code_and_organization_id  (code,organization_id) UNIQUE WHERE (deleted_at IS NULL)
#  index_payment_providers_on_organization_id           (organization_id)
#
# Foreign Keys
#
#  fk_rails_...  (organization_id => organizations.id)
#
