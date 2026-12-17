# frozen_string_literal: true

require "rails_helper"

RSpec.describe "filter_parameter_logging" do # rubocop:disable RSpec/DescribeClass
  subject(:filter) { ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters) }

  it "filters the payment provider credentials sent as GraphQL variables" do
    input = {"apiKey" => "a", "secretKey" => "s", "hmacKey" => "h", "clientSecret" => "c", "tokenSecret" => "t"}

    expect(filter.filter("variables" => {"input" => input})["variables"]["input"].values).to all(eq("[FILTERED]"))
  end
end
