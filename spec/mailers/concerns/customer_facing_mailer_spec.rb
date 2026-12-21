# frozen_string_literal: true

require "rails_helper"

RSpec.describe CustomerFacingMailer do
  # They write to an organization's members or to Lago users, never to its customers.
  let(:member_mailers) do
    %w[AdminMailer ApiKeyMailer DataExportMailer OrganizationMailer PasswordResetMailer SignupMailer]
  end

  before { Rails.autoloaders.main.eager_load_dir(Rails.root.join("app/mailers").to_s) }

  it "is included by every mailer not listed as writing to members" do
    unclassified = ApplicationMailer.descendants.select(&:name).reject { it.include?(described_class) }.map(&:name)

    expect(unclassified).to match_array(member_mailers)
  end
end
