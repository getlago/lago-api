# frozen_string_literal: true

module Types
  class PermissionEnum < Types::BaseEnum
    graphql_name "PermissionEnum"

    description "Permission"

    Permission.permissions_hash.each_key do |permission|
      value permission.tr(":", "_"), value: permission
    end
  end
end
