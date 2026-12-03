# frozen_string_literal: true

require "rails_helper"

RSpec.describe MessageDeliveryAfterCommit do
  describe "#deliver_after_commit" do
    let(:password_reset) { create(:password_reset) }

    it "delivers the email after the commit" do
      freeze_time do
        expect do
          ApplicationRecord.transaction do
            PasswordResetMailer.with(password_reset:).requested.deliver_after_commit(wait: 3.seconds)
            expect(ActionMailer::MailDeliveryJob).not_to have_been_enqueued
          end
        end.to have_enqueued_mail(PasswordResetMailer, :requested)
          .with(params: {password_reset:}, args: [])
          .at(3.seconds.from_now)
      end
    end

    it "does not deliver the email when the transaction rolls back" do
      expect do
        ApplicationRecord.transaction do
          PasswordResetMailer.with(password_reset:).requested.deliver_after_commit
          raise ActiveRecord::Rollback
        end
      end.not_to have_enqueued_mail
    end
  end
end
