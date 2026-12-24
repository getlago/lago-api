# frozen_string_literal: true

module Webhooks
  module CatalogWalletPayload
    private

    def object_serializer
      RenderedBody.new(body: JSON.parse(options.fetch(:payload)))
    end
  end
end
