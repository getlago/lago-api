# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::Integrations::Fonoa::UpdateInput do
  subject { described_class }

  it do
    expect(subject).to accept_argument(:id).of_type("ID")
    expect(subject).to accept_argument(:code).of_type("String")
    expect(subject).to accept_argument(:name).of_type("String")
    expect(subject).to accept_argument(:api_key).of_type("String")
    expect(subject).to accept_argument(:environment).of_type("FonoaEnvironmentEnum")
    expect(subject).to accept_argument(:lookup_enabled).of_type("Boolean")
  end
end
