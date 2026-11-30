# frozen_string_literal: true

# Shared contract for a mailer that includes CustomerFacingMailer. The host group defines `mail` (the message under
# test), `organization` (the persisted organization it is sent for), `subject_line` (the subject in production) and
# `original_recipients` (the To then CC addresses in production).
RSpec.shared_examples "a customer-facing mail" do
  # A mail with attachments is multipart, its HTML part encoded.
  def sandbox_notice(mail)
    Nokogiri::HTML((mail.html_part || mail).body.decoded).at_css("#sandbox_notice")
  end

  context "when the organization is a production one" do
    it "sends it to the customer, without the sandbox notice" do
      expect(Array(mail.to) + Array(mail.cc)).to eq(original_recipients)
      expect(mail.subject).to eq(subject_line)
      expect(sandbox_notice(mail)).to be_nil
    end
  end

  context "when the organization is a sandbox" do
    let(:admin_emails) { %w[sandbox-admin-b@example.com sandbox-admin-a@example.com] }

    before do
      organization.update!(environment: "sandbox", production_organization: create(:organization))

      admin_emails.each do |email|
        create(:membership, organization:, roles: [:admin], user: create(:user, email:))
      end
      create(:membership, organization:, roles: [:manager], user: create(:user, email: "sandbox-manager@example.com"))
      create(:membership, :revoked, organization:, roles: [:admin], user: create(:user, email: "revoked-admin@example.com"))
    end

    it "sends it to the active admins only, marked as a test and naming the original recipients" do
      expect(mail.to).to eq(%w[sandbox-admin-a@example.com sandbox-admin-b@example.com])
      expect(mail.cc).to be_nil
      expect(mail.bcc).to be_nil
      expect(mail.subject).to eq("[TEST] #{subject_line}")
      expect(sandbox_notice(mail).text.strip).to eq("This email would have been sent to #{original_recipients.join(", ")}")
    end

    context "without an active admin" do
      let(:admin_emails) { [] }

      it "sends nothing" do
        expect(mail.message).to be_a(ActionMailer::Base::NullMail)
        expect(mail.to).to be_nil
      end
    end
  end
end
