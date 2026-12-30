# frozen_string_literal: true

class CreateExportsCommitments < ActiveRecord::Migration[8.1]
  def change
    create_view :exports_commitments
    create_view :exports_commitments_taxes
  end
end
