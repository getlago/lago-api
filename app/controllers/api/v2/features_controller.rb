# frozen_string_literal: true

module Api
  module V2
    class FeaturesController < BaseController
      cursor_paginated_index(::Entitlement::Feature)
      date_range_filtered_index(:created_at)
      serializable_with ::V2::Entitlement::FeatureSerializer, expand_on: %i[show create]

      def show
        feature = current_organization.features.find_by(code: params[:code])

        return not_found_error(resource: "feature") unless feature

        render_feature(feature)
      end

      def index
        result = ::Entitlement::FeaturesQuery.call(
          organization: current_organization,
          pagination: cursor,
          search_term: params[:search_term],
          filters: date_range_filters
        )

        if result.success?
          render_features(result.features)
        else
          render_error_response(result)
        end
      end

      def create
        shape_errors = privileges_shape_errors
        return validation_errors(errors: shape_errors) if shape_errors

        attributes = params.expect(feature: [:code, :name, :description, privileges: [[:code, :name, :value_type, {select_options: []}]]])
        # Indifferent access down to the privileges: symbolize_keys would turn their keys into strings.
        create_params = attributes.to_h
        create_params[:privileges] = create_params[:privileges].map { privilege_params(it) } if create_params[:privileges].present?

        result = ::Entitlement::FeatureCreateService.call(
          organization: current_organization,
          params: create_params,
          indexed_errors: true
        )

        if result.success?
          render_feature(result.feature)
        else
          render_error_response(result)
        end
      end

      def update
        attributes = params.expect(feature: [:name, :description])

        result = ::Entitlement::FeatureUpdateService.call(
          # The service answers not found for an unknown or discarded code.
          feature: current_organization.features.find_by(code: params[:code]),
          params: attributes.to_h.symbolize_keys,
          # PUT included: with partial: false the service discards every privilege missing from the params.
          partial: true
        )

        if result.success?
          render_feature(result.feature)
        else
          render_error_response(result)
        end
      end

      def destroy
        feature = current_organization.features.find_by(code: params[:code])
        result = ::Entitlement::FeatureDestroyService.call(feature:)

        if result.success?
          render_feature(result.feature)
        else
          render_error_response(result)
        end
      end

      private

      def resource_name
        "feature"
      end

      # params.expect drops a scalar, a single object and the non-object items of a list, so the raw
      # shape is checked first. A blank value ({}, [], null) creates the feature alone.
      def privileges_shape_errors
        feature = params[:feature]
        return unless feature.is_a?(ActionController::Parameters)

        raw = feature[:privileges]
        return if raw.blank?
        return {privileges: ["value_is_invalid"]} unless raw.is_a?(Array)

        index = raw.index { !it.is_a?(ActionController::Parameters) }
        if index
          {BaseService::ValidationFailure.item_field(:privileges, index, :base) => ["value_is_invalid"]}
        end
      end

      # As PrivilegeCreateService#attributes, except that the value_type key is always set: v2 refuses a
      # missing value_type rather than keeping the string default.
      def privilege_params(item)
        value_type = item[:value_type]

        {
          code: item[:code],
          name: item[:name],
          value_type:,
          config: Utils::Entitlement.privilege_config(value_type, item[:select_options])
        }
      end
    end
  end
end
