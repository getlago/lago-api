# frozen_string_literal: true

# Included by every mailer that writes to an organization's customers. A sandbox never reaches them: its emails go
# to its admins instead, marked as a test and naming the addresses they would have been sent to. A deactivated
# organization, or a sandbox locked with it, sends none.
module CustomerFacingMailer
  extend ActiveSupport::Concern

  TEST_SUBJECT_PREFIX = "[TEST]"

  def mail(headers = {}, &)
    organization = email_organization
    # Not calling `super` leaves a null message, so nothing is delivered.
    return if organization&.billing_paused?
    return super unless organization&.sandbox?

    admin_emails = organization.admins.map(&:email).compact_blank.uniq.sort
    if admin_emails.empty?
      Rails.logger.warn(
        "Sandbox email not sent: organization #{organization.id} has no active admin (#{self.class.name}##{action_name})"
      )
      return
    end

    @sandbox_notice = sandbox_notice(headers)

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

  # Built here, inside the locale the mailer set around `mail`.
  def sandbox_notice(headers)
    recipients = (addresses(headers[:to]) + addresses(headers[:cc])).uniq
    copies = addresses(headers[:bcc]).uniq - recipients
    if copies.empty?
      I18n.t("email.sandbox.redirected_notice", recipients: recipients.join(", "))
    else
      I18n.t("email.sandbox.redirected_notice_with_copy", recipients: recipients.join(", "), copies: copies.join(", "))
    end
  end

  # A customer email can hold several addresses separated by commas.
  def addresses(value)
    Array(value).flat_map { it.to_s.split(",") }.map(&:strip).compact_blank
  end

  def email_organization
    raise NotImplementedError, "#{self.class.name} must define the organization it emails for"
  end
end
