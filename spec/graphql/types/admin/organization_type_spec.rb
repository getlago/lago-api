# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::Admin::OrganizationType do
  subject { described_class }

  it do
    expect(subject.graphql_name).to eq("AdminOrganization")
    expect(subject).to have_field(:created_at).of_type("ISO8601DateTime!")
    expect(subject).to have_field(:deletion_request).of_type("AdminOrganizationDeletionRequest")
    expect(subject).to have_field(:email).of_type("String")
    expect(subject).to have_field(:activation_status).of_type("OrganizationActivationStatusEnum!")
    expect(subject).to have_field(:deactivated_at).of_type("ISO8601DateTime")
    expect(subject).to have_field(:deactivated_by_email).of_type("String")
    expect(subject).to have_field(:deactivation_note).of_type("String")
    expect(subject).to have_field(:deactivation_reason).of_type("AdminDeactivationReasonEnum")
    expect(subject).to have_field(:environment).of_type("OrganizationEnvironmentEnum!")
    expect(subject).to have_field(:feature_flags).of_type("[String!]!")
    expect(subject).to have_field(:id).of_type("ID!")
    expect(subject).to have_field(:name).of_type("String!")
    expect(subject).to have_field(:premium_integrations).of_type("[String!]!")
    expect(subject).to have_field(:production_organization).of_type("LinkedOrganization")
    expect(subject).to have_field(:sandbox_organization).of_type("LinkedOrganization")
    expect(subject).to have_field(:self_serve).of_type("Boolean!")
  end
end
