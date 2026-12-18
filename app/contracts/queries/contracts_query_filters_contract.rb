# frozen_string_literal: true

module Queries
  class ContractsQueryFiltersContract < Dry::Validation::Contract
    params do
      optional(:has_plan).maybe(:bool)
    end
  end
end
