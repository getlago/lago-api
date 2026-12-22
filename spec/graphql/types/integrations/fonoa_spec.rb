# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::Integrations::Fonoa do
  subject { described_class }

  it do
    expect(subject).to have_field(:id).of_type("ID!")
    expect(subject).to have_field(:code).of_type("String!")
    expect(subject).to have_field(:name).of_type("String!")
    expect(subject).not_to have_field(:api_key)
  end
end
