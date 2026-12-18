# frozen_string_literal: true

module Clock
  # A finance assistant export is a blob that no record owns, useless once its link expires: nothing else deletes it, not
  # even the purge of its organization.
  class FinanceExportsCleanupJob < ClockJob
    unique :until_executed, on_conflict: :log

    def perform
      # The literal predicate of `index_active_storage_blobs_on_finance_exports`, so that the index serves it.
      ActiveStorage::Blob.unattached
        .where("active_storage_blobs.filename LIKE '%_finance_export.csv'")
        # `_` is a wildcard in LIKE: the suffix must match exactly.
        .where("right(active_storage_blobs.filename, 19) = '_finance_export.csv'")
        .where(created_at: ...FinanceAssistant::ExportService::EXPIRATION_PERIOD.ago)
        .find_each do |blob|
          # The file first, unlike `Blob#purge`: when deleting it fails, the row stays for the next run.
          blob.delete
          blob.destroy!
        end
    end
  end
end
