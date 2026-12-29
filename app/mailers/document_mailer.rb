# frozen_string_literal: true

class DocumentMailer < ApplicationMailer
  include CustomerFacingMailer

  def loggable?
    true
  end

  def log(**context)
    super(document:, message: created, **context) if created.present? && document.present?
  end

  # Memoizes nil too: a mail that is not sent leaves a NullMail, which has no attachments to rebuild it on.
  def created
    if defined?(@created)
      @created
    else
      @created = create_mail
    end
  end

  def document
  end

  private

  def email_organization
    document&.organization
  end
end
