# frozen_string_literal: true

class InvoiceMailerPreview < BasePreviewMailer
  def created
    organization = FactoryBot.create(:organization)
    billing_entity = FactoryBot.create(
      :billing_entity,
      organization:,
      name: "ACME Corp",
      email: "billing@acme.example"
    )
    customer = FactoryBot.create(:customer, organization:, billing_entity:, email: "customer@example.com")

    # Fees $50 - coupons $10 = $40 excl. tax, + taxes $8 = $48 incl. tax.
    # Due: $48 - credit notes $8 - free credits $10 - prepaid credits $30 = $0.
    invoice = FactoryBot.create(
      :invoice,
      organization:,
      billing_entity:,
      customer:,
      status: :finalized,
      currency: "USD",
      fees_amount_cents: 5000,
      coupons_amount_cents: 1000,
      sub_total_excluding_taxes_amount_cents: 4000,
      taxes_amount_cents: 800,
      sub_total_including_taxes_amount_cents: 4800,
      credit_notes_amount_cents: 800,
      prepaid_granted_credit_amount_cents: 1000,
      prepaid_purchased_credit_amount_cents: 3000,
      prepaid_credit_amount_cents: 4000,
      total_amount_cents: 0
    )

    # Upload now: attach uploads after commit, and the preview transaction never commits.
    # The attached file also makes InvoiceMailer#ensure_pdf skip the PDF generation.
    pdf = ActiveStorage::Blob.create_and_upload!(
      io: StringIO.new(File.read(Rails.root.join("spec/fixtures/blank.pdf"))),
      filename: "invoice.pdf",
      content_type: "application/pdf"
    )
    invoice.file.attach(pdf)

    InvoiceMailer.with(invoice:).created
  end
end
