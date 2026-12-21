# frozen_string_literal: true

module WebhookFeesHelper
  def last_payload
    Webhook.order(created_at: :desc).first.payload["invoice"]
  end

  # Adds `count` fees to the invoice: one from the factory, the others copied from it in a
  # single insert, as creating 1,500 fees through the factory is too slow.
  def insert_fees(target_invoice, count)
    return if count <= 0

    template = create(:fee, invoice: target_invoice).attributes.except("id", "created_at", "updated_at")
    return if count == 1

    rows = Array.new(count - 1) { template.merge("id" => SecureRandom.uuid, "created_at" => Time.current, "updated_at" => Time.current) }
    Fee.insert_all!(rows) # rubocop:disable Rails/SkipsModelValidations
  end
end
