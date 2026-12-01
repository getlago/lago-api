# frozen_string_literal: true

module PaymentReceipts
  class GeneratePdfAndNotifyJob < ApplicationJob
    queue_as do
      if ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_PDFS"])
        :pdfs
      else
        :low_priority
      end
    end

    def perform(payment_receipt:, email:)
      PaymentReceipts::GenerateDocumentsJob.perform_after_commit(payment_receipt:, notify: email)
    end
  end
end
