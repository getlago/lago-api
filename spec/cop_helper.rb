# frozen_string_literal: true

require "rails_helper"
require "rubocop"
# `rubocop/rspec/support` includes `CopHelper` in every example group, and its `before(:all)` loads the
# RuboCop plugins again for each spec file of the run. Only the cop specs get these helpers.
require "rubocop/rspec/cop_helper"
require "rubocop/rspec/expect_offense"
require "rubocop/rspec/shared_contexts"

# Load all custom cops
Dir[Rails.root.join("dev/cops/**/*.rb")].each do |file|
  require file
end

RSpec.configure do |config|
  config.define_derived_metadata(file_path: %r{/spec/lib/cops/}) do |metadata|
    metadata[:cop_spec] = true
  end
  config.include CopHelper, :cop_spec
  config.include RuboCop::RSpec::ExpectOffense, :cop_spec
  config.include_context "config", :config
end
