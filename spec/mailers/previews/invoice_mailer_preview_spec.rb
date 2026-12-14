# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("spec/mailers/previews/base_preview_mailer")
require Rails.root.join("spec/mailers/previews/invoice_mailer_preview")

RSpec.describe InvoiceMailerPreview do
  describe ".call(:created)" do
    subject(:message) { described_class.call(:created) }

    it "renders the invoice email with its total and amount due" do
      html = message.html_part.body.decoded

      expect(html).to include("Invoice total (incl. tax)", "$48.00", "Total due")
    end
  end
end
