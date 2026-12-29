# frozen_string_literal: true

module Lago
  # psql flags for loading db/structure.sql, each turned on by an environment variable. Off by default.
  # --single-transaction: psql adds primary keys long after the tables, and a process that reads a table in between
  # (a worker started next to a new database) caches its model without a primary key.
  module StructureLoad
    MAPPING = [
      {env: "LAGO_STRUCTURE_LOAD_SINGLE_TRANSACTION", type: :boolean, flag: "--single-transaction"}
    ].freeze

    # ActiveRecord looks the flags up by adapter with a Symbol key.
    def self.flags(env: ENV)
      flags = MAPPING.filter_map { |option| option[:flag] if ActiveModel::Type.lookup(option[:type]).cast(env[option[:env]]) }
      flags.empty? ? {} : {postgresql: flags}
    end
  end
end
