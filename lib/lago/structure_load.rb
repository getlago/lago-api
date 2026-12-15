# frozen_string_literal: true

module Lago
  # psql loads db/structure.sql statement by statement, and adds primary keys long after the tables. A process that
  # reads a table in between (a worker started next to a new database) caches its model without a primary key.
  # LAGO_STRUCTURE_LOAD_SINGLE_TRANSACTION loads it in one transaction instead. Off by default.
  module StructureLoad
    ENV_VAR = "LAGO_STRUCTURE_LOAD_SINGLE_TRANSACTION"

    def self.flags(value: ENV[ENV_VAR])
      return {} unless ActiveModel::Type::Boolean.new.cast(value)

      {"postgresql" => ["--single-transaction"]}
    end
  end
end
