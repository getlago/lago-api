# frozen_string_literal: true

require "json"
require "securerandom"
require "time"

module Sample
  # A small Rack application, as a team that uses the library would have: orders of a tenant, behind a
  # token. Shipping an order enqueues a job, and the job notifies the outside.
  class App
    Tenant = Struct.new(:name, :token, :orders, keyword_init: true)

    class << self
      attr_accessor :notifier
      attr_reader :tenants, :jobs, :offset

      def reset
        @tenants = []
        @jobs = []
        @offset = 0
        @notifier = ->(_payload) {}
      end

      # The clock of the application: the real one, moved by an offset.
      def now
        Time.now.utc + offset
      end

      def travel(time)
        @offset = time - Time.now
      end

      def create_tenant(name)
        Tenant.new(name:, token: SecureRandom.hex(8), orders: []).tap { |tenant| tenants << tenant }
      end

      def ship(tenant, code)
        order = tenant.orders.find { |each_order| each_order["code"] == code }
        order["status"] = "shipped"
        jobs << -> { notifier.call({"event" => "order.shipped", "tenant" => tenant.name, "order" => order.dup}) }
        order
      end

      def run_jobs(_context = nil)
        jobs.shift.call while jobs.any?
      end

      def call(env)
        tenant = tenants.find { |each_tenant| each_tenant.token == env["HTTP_X_TOKEN"] }
        return json(401, "code" => "unauthorized") unless tenant

        route(tenant, env["REQUEST_METHOD"], env["PATH_INFO"], env["QUERY_STRING"].to_s, env["rack.input"]&.read.to_s)
      end

      private

      def route(tenant, verb, path, query, body)
        code = path[%r{\A/orders/([^/]+)\z}, 1]
        order = tenant.orders.find { |each_order| each_order["code"] == code }
        if verb == "POST" && path == "/orders"
          create(tenant, JSON.parse(body).fetch("order"))
        elsif verb == "GET" && path == "/orders"
          status = query[/status=(\w+)/, 1]
          orders = tenant.orders.select { |each_order| status.nil? || each_order["status"] == status }
          json(200, "orders" => orders, "meta" => {"count" => orders.size})
        elsif code && order.nil?
          json(404, "code" => "order_not_found")
        elsif verb == "GET" && code
          json(200, "order" => order)
        elsif verb == "DELETE" && code
          tenant.orders.delete(order)
          json(200, "order" => order)
        else
          json(404, "code" => "not_found")
        end
      end

      def create(tenant, attributes)
        quantity = attributes["quantity"]
        unless quantity.is_a?(Integer) && quantity.positive?
          return json(422, "code" => "validation_errors", "details" => {"quantity" => ["value_is_invalid"]})
        end

        order = {"code" => attributes["code"], "quantity" => quantity, "status" => "open", "note" => attributes["note"],
                 "reference" => SecureRandom.uuid, "created_at" => now.iso8601}
        tenant.orders << order
        json(200, "order" => order)
      end

      def json(status, body)
        [status, {"content-type" => "application/json"}, [JSON.generate(body)]]
      end
    end

    reset
  end
end
