# frozen_string_literal: true

module Mutations
  module PaymentProviders
    module CheckoutCom
      class Base < BaseMutation
        graphql_name "Base"

        include AuthenticableApiUser
        include RequiredOrganization

        def resolve(**args)
          result = ::PaymentProviders::CheckoutComService
            .new(context[:current_user])
            .create_or_update(**args.merge(organization: current_organization))

          result.success? ? result.checkout_com_provider : result_error(result)
        end
      end
    end
  end
end
