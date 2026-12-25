# frozen_string_literal: true

module Scenarios
  # Runs GraphQL queries for a scenario: GraphQLHelper defines `controller`,
  # which a request spec already has.
  class GraphQLClient
    include GraphQLHelper
  end

  # Members: the `membership` builder creates a member with a role, and a GraphQL step runs in the
  # process as its `user` (an admin by default), with the permissions of the role or its `permissions`.
  # It is also the executor of the GraphQL steps.
  class Members
    ROLES = %w[admin manager finance].freeze

    def install(config)
      config.builder "membership",
        validate: lambda { |step, at, _load|
          at.call("`membership` takes `role`") if (step.args.keys - %w[role]).any?
          at.call("a `membership` is also a member of the sandbox: it takes no `organization`") if step.options.key?("organization")
          at.call("`role` must be one of #{ROLES.join(", ")}") if step.args.key?("role") && !ROLES.include?(step.args["role"])
        },
        call: ->(context, step) { create(context, step.args) }
      config.option "user", on: %i[graphql catalog_graphql]
      config.option "permissions",
        on: %i[graphql catalog_graphql],
        validate: lambda { |_step, permissions, at, _load|
          unknown = permissions.is_a?(Array) ? permissions - Permission::DATA.keys : nil
          at.call("`permissions` takes a list of config/permissions.yml permissions: #{unknown}") unless unknown&.empty?
        }
    end

    # The executor of the GraphQL steps: the query runs in the process, as a member of the organization.
    def call(context, step, query:, variables:)
      options = step.options
      membership = options["user"] || default_admin(context)
      organization = options.fetch("organization") { context.bindings["organization"] }
      role = roles(context).fetch(membership.id)
      membership = membership.user.memberships.find_by!(organization:) unless membership.organization == organization
      GraphQLClient.new.execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        current_membership: membership,
        permissions: options.fetch("permissions") { Permission.permissions_hash(role) },
        query:,
        variables:
      ).to_h
    end

    private

    # A member of the organization, and of its sandbox when it has one, with the same role.
    def create(context, args)
      role = args.fetch("role", "admin")
      membership = context.host.create(:membership, organization: context.bindings["organization"], role: predefined_role(context, role))
      if (sandbox = context.bindings["sandbox"])
        context.host.create(:membership, organization: sandbox, user: membership.user, role: predefined_role(context, role))
      end
      roles(context)[membership.id] = role
      membership
    end

    # The admin member that runs the GraphQL steps without `user`.
    def default_admin(context)
      context.state(self)[:admin] ||= create(context, {})
    end

    def roles(context)
      context.state(self)[:roles] ||= {}
    end

    def predefined_role(context, code)
      Role.find_by(code:, organization_id: nil) || context.host.create(:role, code.to_sym)
    end
  end
end
