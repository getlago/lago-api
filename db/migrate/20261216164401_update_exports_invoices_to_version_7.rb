# frozen_string_literal: true

class UpdateExportsInvoicesToVersion7 < ActiveRecord::Migration[8.1]
  def change
    update_view :exports_invoices, version: 7, revert_to_version: 6
  end
end
