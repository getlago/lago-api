# frozen_string_literal: true

require_relative "boot"

require "rails/all"
require_relative "../lib/lago/structure_load"

Bundler.require(*Rails.groups)

module LagoApi
  class Application < Rails::Application
    config.load_defaults 8.1

    # YJIT is disabled by default, enable it with LAGO_ENABLE_YJIT=true
    config.yjit = ActiveModel::Type::Boolean.new.cast(ENV["LAGO_ENABLE_YJIT"]) || false

    # TODO: Should be turned to false
    config.add_autoload_paths_to_load_path = true
    # config.autoload_lib(ignore: %w[task])
    config.eager_load_paths += %W[
      #{config.root}/lib
      #{config.root}/lib/lago_http_client
      #{config.root}/lib/lago_mcp_client
      #{config.root}/lib/lago_utils
      #{config.root}/lib/lago_eu_vat
      #{config.root}/app/views/helpers
      #{config.root}/app/support
    ]

    config.api_only = true
    config.active_job.queue_adapter = :sidekiq
    config.active_storage.variant_processor = :disabled
    config.lago_front_url = ENV["LAGO_FRONT_URL"].presence || "https://app.getlago.com"

    # A proxy with a public address (CDN, external load balancer) is not trusted by default, so without it
    # `request.remote_ip` returns the proxy IP and every client shares the per-IP auth limits.
    if ENV["LAGO_TRUSTED_PROXIES"].present?
      config.action_dispatch.trusted_proxies = ActionDispatch::RemoteIp::TRUSTED_PROXIES +
        ENV["LAGO_TRUSTED_PROXIES"].split(",").map(&:strip).compact_blank.map { IPAddr.new(it) }
    end

    # Configuration for active record encryption
    config.active_record.encryption.hash_digest_class = OpenSSL::Digest::SHA1
    config.active_record.encryption.primary_key = ENV["ENCRYPTION_PRIMARY_KEY"] || ENV["LAGO_ENCRYPTION_PRIMARY_KEY"]
    config.active_record.encryption.deterministic_key = ENV["ENCRYPTION_DETERMINISTIC_KEY"] || ENV["LAGO_ENCRYPTION_DETERMINISTIC_KEY"]
    config.active_record.encryption.key_derivation_salt = ENV["ENCRYPTION_KEY_DERIVATION_SALT"] || ENV["LAGO_ENCRYPTION_KEY_DERIVATION_SALT"]
    config.active_record.schema_format = :sql

    ActiveRecord::Tasks::DatabaseTasks.structure_dump_flags = [
      "--clean",
      "--if-exists",
      "--no-comments",
      "--no-publications",
      "--exclude-table=enriched_events_p*"
    ]
    ActiveRecord::Tasks::DatabaseTasks.structure_load_flags = Lago::StructureLoad.flags

    config.i18n.load_path += Dir[Rails.root.join("config/locales/**/*.{rb,yml}")]
    config.i18n.available_locales = %i[en fr nb de it es sv pt-BR zh-TW sk]
    config.i18n.default_locale = :en

    config.generators do |g|
      g.orm(:active_record, primary_key_type: :uuid)
    end

    config.active_support.cache_format_version = 7.1

    config.api_key_cache_ttl = 1.hour

    # The Origin header a browser sends from a page at this URL, e.g. "https://app.getlago.com".
    def self.origin_of(url)
      uri = URI(url)
      port = ":#{uri.port}" unless uri.port == uri.default_port

      "#{uri.scheme}://#{uri.host&.downcase}#{port}"
    end

    def self.http_url?(url)
      uri = URI.parse(url)

      uri.is_a?(URI::HTTP) && uri.host.present?
    rescue URI::InvalidURIError
      false
    end

    # The origins of a comma-separated list of URLs, read from the environment variable `name`.
    def self.origins_of(urls, name:)
      urls.to_s.split(",").map(&:strip).compact_blank.map do |url|
        raise ArgumentError, "#{name} must list http(s) URLs with a host; got #{url.inspect}" unless http_url?(url)

        origin_of(url)
      end
    end
  end
end

require_relative "../lib/active_job/uniqueness/strategies/until_executed_patch"
require_relative "../lib/active_job/logging"
require_relative "../lib/active_job/json_log_subscriber"
require_relative "../app/serializers/active_job/metered_item_serializer"

# Deferred because the serializer's `klass` references an autoloaded constant.
Rails.application.config.after_initialize do
  ActiveJob::Serializers.add_serializers(ActiveJob::MeteredItemSerializer)
end
