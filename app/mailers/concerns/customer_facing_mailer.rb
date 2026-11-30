# frozen_string_literal: true

# Included by every mailer that writes to an organization's customers. A sandbox never reaches them: its emails go
# to its admins instead, marked as a test and naming the addresses they would have been sent to.
module CustomerFacingMailer
  extend ActiveSupport::Concern

  TEST_SUBJECT_PREFIX = "[TEST]"

  def mail(headers = {}, &)
    organization = email_organization
    return super unless organization&.sandbox?

    admin_emails = organization.admins.map(&:email).compact_blank.uniq.sort
    # Not calling `super` leaves a null message, so nothing is delivered.
    return if admin_emails.empty?

    @sandbox_original_recipients = (Array(headers[:to]) + Array(headers[:cc])).compact_blank.uniq

    super(
      headers.merge(
        to: admin_emails,
        cc: nil,
        bcc: nil,
        subject: "#{TEST_SUBJECT_PREFIX} #{headers[:subject]}"
      ),
      &
    )
  end

  private

  def email_organization
    raise NotImplementedError, "#{self.class.name} must define the organization it emails for"
  end
end
