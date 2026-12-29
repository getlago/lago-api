# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::Integrations::Fonoa::EnvironmentEnum do
  it "enumerizes the correct values" do
    expect(described_class.graphql_name).to eq("FonoaEnvironmentEnum")
    expect(described_class.values.keys).to match_array(%w[production test])
  end
end
