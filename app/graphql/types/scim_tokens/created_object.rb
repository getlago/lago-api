# frozen_string_literal: true

module Types
  module ScimTokens
    # Returned only by createScimToken: the plaintext token exists on the record that was just created.
    class CreatedObject < Object
      graphql_name "CreatedScimToken"

      field :token, String, null: false
    end
  end
end
