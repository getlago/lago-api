# frozen_string_literal: true

class WalletStamp < ApplicationRecord
  self.record_timestamps = false

  belongs_to :organization
  belongs_to :customer

  def readonly?
    persisted? || super
  end
end

# == Schema Information
#
# Table name: wallet_stamps
# Database name: primary
#
#  id              :uuid             not null, primary key
#  effective_from  :datetime         not null
#  wallet_code     :string
#  created_at      :datetime         not null
#  customer_id     :uuid             not null
#  organization_id :uuid             not null
#
# Indexes
#
#  idx_wallet_stamps_customer_effective_from  (customer_id,effective_from DESC,created_at DESC,id DESC)
#  index_wallet_stamps_on_organization_id     (organization_id)
#
# Foreign Keys
#
#  fk_rails_...  (customer_id => customers.id)
#  fk_rails_...  (organization_id => organizations.id)
#
