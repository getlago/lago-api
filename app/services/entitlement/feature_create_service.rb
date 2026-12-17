# frozen_string_literal: true

module Entitlement
  class FeatureCreateService < BaseService
    Result = BaseResult[:feature]

    # indexed_errors: native v2 names the failing privilege, while v1 and GraphQL read the privilege.* and base fields.
    def initialize(organization:, params:, indexed_errors: false)
      @organization = organization
      @params = params.to_h.with_indifferent_access
      @indexed_errors = indexed_errors
      super
    end

    activity_loggable(
      action: "feature.created",
      record: -> { result.feature }
    )

    def call
      return result.not_found_failure!(resource: "organization") unless organization

      if Utils::Entitlement.privileges_param_invalid?(params[:privileges])
        return result.single_validation_failure!(field: :privileges, error_code: "value_is_invalid")
      end

      if indexed_errors && (non_string_index = Utils::Entitlement.non_string_privilege_code_index(params[:privileges]))
        return result.single_validation_failure!(
          field: BaseService::ValidationFailure.item_field(:privileges, non_string_index, :code),
          error_code: "value_is_invalid"
        )
      end

      duplicated_index = Utils::Entitlement.duplicated_privilege_code_index(params[:privileges], skip_blank: indexed_errors)
      if duplicated_index && indexed_errors
        return result.single_validation_failure!(
          field: BaseService::ValidationFailure.item_field(:privileges, duplicated_index, :code),
          error_code: "value_already_exist"
        )
      elsif duplicated_index
        return result.single_validation_failure!(field: :"privilege.code", error_code: "value_is_duplicated")
      end

      # Each privilege param creates at most one privilege.
      if Array(params[:privileges]).size > PrivilegeCreateService::MAX_PRIVILEGES
        return result.single_validation_failure!(
          field: indexed_errors ? :privileges : :base,
          error_code: "too_many_privileges",
          meta: {max_items: PrivilegeCreateService::MAX_PRIVILEGES}
        )
      end

      ActiveRecord::Base.transaction do
        feature = Feature.create!(
          organization:,
          code: Utils::Entitlement.stripped_code(params[:code]),
          name: params[:name],
          description: params[:description]
        )

        if params[:privileges].present?
          create_privileges(feature, params[:privileges])
        end

        result.feature = feature
      end

      SendWebhookJob.perform_after_commit("feature.created", result.feature)

      result
    rescue BaseService::ValidationFailure
      result
    rescue ActiveRecord::RecordInvalid => e
      if e.record.is_a?(Privilege)
        # because you can get "code" error from feature or privilege, I think prefixing the field name is helpful!
        result.record_validation_failure!(record: e.record) { :"privilege.#{it}" }
      else
        result.record_validation_failure!(record: e.record)
      end
    rescue ActiveRecord::RecordNotUnique
      result.single_validation_failure!(field: :code, error_code: "value_already_exist")
    end

    private

    attr_reader :organization, :params, :indexed_errors

    def create_privileges(feature, privileges_params)
      privileges_params.each_with_index do |privilege_params, index|
        privilege = feature.privileges.new(
          organization:,
          code: Utils::Entitlement.stripped_code(privilege_params[:code]),
          name: privilege_params[:name]
        )
        privilege.value_type = privilege_params[:value_type] if privilege_params.has_key? :value_type
        privilege.config = privilege_params[:config] if privilege_params.has_key? :config

        privilege.save!
      rescue ActiveRecord::RecordInvalid => e
        raise unless indexed_errors

        result.fail_with_error!(indexed_privilege_failure(e.record.errors, index)).raise_if_error!
      end
    end

    # v2 receives config as select_options. A missing value_type also fails the inclusion validation,
    # which says nothing more than value_is_mandatory.
    def indexed_privilege_failure(errors, index)
      failure = BaseService::ValidationFailure.from_errors(result, errors).remap(result) do
        BaseService::ValidationFailure.item_field(:privileges, index, (it == :config) ? :select_options : it)
      end
      messages = failure.messages.transform_values do |codes|
        codes.include?("value_is_mandatory") ? codes - ["value_is_invalid"] : codes
      end

      BaseService::ValidationFailure.new(result, messages:, meta: failure.meta)
    end
  end
end
