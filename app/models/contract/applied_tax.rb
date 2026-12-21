# frozen_string_literal: true

# A contract's own taxes. Its fees take them after their rate card's, and before its plan's.
class Contract::AppliedTax < ApplicationRecord
  include PaperTrailTraceable

  self.table_name = "contracts_taxes"

  belongs_to :contract
  belongs_to :tax
  belongs_to :organization

  # The links of kept taxes, in the order of the v2 lists. It selects the columns of
  # `contracts_taxes` only, and the join adds no duplicates since a link points at a single tax.
  scope :listed, -> { joins(:tax).merge(Tax.kept).order(::CursorPagination::DEFAULT_SORT) }
end

# == Schema Information
#
# Table name: contracts_taxes
# Database name: primary
#
#  id              :uuid             not null, primary key
#  created_at      :datetime         not null
#  updated_at      :datetime         not null
#  contract_id     :uuid             not null
#  organization_id :uuid             not null
#  tax_id          :uuid             not null
#
# Indexes
#
#  index_contracts_taxes_on_contract_id_and_tax_id  (contract_id,tax_id) UNIQUE
#  index_contracts_taxes_on_organization_id         (organization_id)
#  index_contracts_taxes_on_tax_id                  (tax_id)
#
# Foreign Keys
#
#  fk_rails_...  (contract_id => contracts.id)
#  fk_rails_...  (organization_id => organizations.id)
#  fk_rails_...  (tax_id => taxes.id)
#
