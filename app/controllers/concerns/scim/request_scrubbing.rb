# frozen_string_literal: true

module Scim
  # A SCIM request carries emails in its body, query string, path and error messages. This keeps them out of the log
  # line, the metrics, the Sentry events and the request span: call scrub_request before process_action. The database
  # and service spans are not cleaned.
  module RequestScrubbing
    extend ActiveSupport::Concern

    FILTERED = "[FILTERED]"

    # Everything else in a path may be personal: identity providers can put a user name there.
    KNOWN_SEGMENT = /\A(?:
      scim|v2|Users?|Groups?|ServiceProviderConfig|ResourceTypes|Schemas|
      \h{8}-\h{4}-\h{4}-\h{4}-\h{12}|
      urn:ietf:params:scim:schemas:[\w.:]+
    )\z/x

    # Any other header may be personal: a proxy can copy the raw URL into one, such as X-Original-URI.
    SENTRY_HEADERS = %w[Accept Content-Length Content-Type Host User-Agent X-Request-Id].freeze

    # Extends the request of one call. The Rails instrumentation, so the log line, reads these two methods.
    module FilteredRequest
      # Without the query string, whose bare keys Rails does not filter.
      def filtered_path
        segments = path.split("/").map do |segment|
          (segment.empty? || KNOWN_SEGMENT.match?(CGI.unescape(segment))) ? segment : FILTERED
        end
        segments.join("/")
      end

      # The metrics label a request with its controller.
      def filtered_parameters
        path_parameters.slice(:controller, :action).with_indifferent_access
      end
    end

    private

    def scrub_request
      request.extend(FilteredRequest)
      scrub_opentelemetry_span
      # Datadog only sets the URL of a span that has none.
      request.env["datadog.rack_request_span"]&.set_tag("http.url", request.filtered_path)
      scrub_sentry_events
    end

    # The span was started with the raw values, before the controller.
    def scrub_opentelemetry_span
      span = OpenTelemetry::Instrumentation::Rack.current_span

      if span.recording?
        filtered = {
          "http.target" => request.filtered_path, "url.path" => request.filtered_path, "url.query" => FILTERED
        }
        filtered.slice(*span.attributes.keys).each { |name, value| span.set_attribute(name, value) }
      end
    end

    # The scope lasts as long as the request, but Sentry shares one list of processors between a scope and its copies:
    # without a list of its own, the processor would stay and rewrite the events of every later request.
    def scrub_sentry_events
      Sentry.configure_scope do |scope|
        scope.send(:event_processors=, scope.event_processors.dup)
        scope.add_event_processor do |event, hint|
          scrub_sentry_request(event.request) if event.request
          # Until an action names it, a transaction has the raw path as its name.
          event.transaction = request.filtered_path if event.transaction_info&.dig(:source) == :url
          event.try(:exception)&.values&.each { it.value = safe_error_message(hint[:exception]) }
          scrub_sentry_sql(event)
          event
        end
      end
    end

    def scrub_sentry_request(sentry_request)
      sentry_request.url = "#{request.base_url}#{request.filtered_path}"
      sentry_request.headers = sentry_request.headers.slice(*SENTRY_HEADERS)
    end

    # Without prepared statements, as in production, the SQL holds the values.
    def scrub_sentry_sql(event)
      event.try(:breadcrumbs)&.each { it.data = it.data.except(:sql) if it.category == "sql.active_record" }
      event.try(:spans)&.each { it[:description] = FILTERED if it[:op] == "db.sql.active_record" }
    end

    # What can be reported of an error: a database message quotes the values of the row, its code and constraint do not.
    def safe_error_message(error)
      result = database_result(error)
      sqlstate = result&.error_field(PG::PG_DIAG_SQLSTATE)
      constraint = result&.error_field(PG::PG_DIAG_CONSTRAINT_NAME)
      details = [("SQLSTATE #{sqlstate}" if sqlstate), ("constraint #{constraint}" if constraint)].compact

      details.join(", ").presence || FILTERED
    end

    # Rails wraps the PG::Error, which is its cause. A lost connection has no result.
    def database_result(error)
      chain = [error]
      chain << chain.last.cause while chain.last.cause
      chain.grep(PG::Error).filter_map(&:result).first
    end
  end
end
