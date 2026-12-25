# frozen_string_literal: true

module Scenarist
  # An ActiveRecord record bound by a step reads as its attributes: `$account.id`, or a record compared
  # with an expected hash.
  class ActiveRecordValues
    def install(config)
      config.normalize(::ActiveRecord::Base, &:attributes)
    end
  end
end
