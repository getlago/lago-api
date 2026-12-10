# frozen_string_literal: true

require "rails_helper"

RSpec.describe "API v2 routing parity" do
  def api_routes(version)
    Rails.application.routes.routes.filter_map do |route|
      path = route.path.spec.to_s.delete_suffix("(.:format)")
      next unless path.start_with?("/api/#{version}/")

      [route.verb, path.sub("/api/#{version}", "")]
    end
  end

  it "exposes v1 endpoints under v2 except retired paths" do
    missing = api_routes("v1") - api_routes("v2")
    missing.reject! { |_, path| path.match?(%r{\A/credit_notes/[^/]+/download\z}) }
    missing.reject! do |_, path|
      %w[/events/:id /events_enriched /events/estimate_fees /events/estimate_instant_fees /events/batch_estimate_instant_fees].include?(path)
    end
    missing.reject! { |_, path| path.start_with?("/webhooks/") }

    expect(missing).to be_empty
  end

  it "draws the v1 plan metadata routes under /api/v1 only" do
    paths = Rails.application.routes.routes
      .select { |route| route.defaults[:controller] == "api/v1/plans/metadata" }
      .map { |route| route.path.spec.to_s }

    expect(paths).not_to be_empty
    expect(paths).to all(start_with("/api/v1/"))
  end

  it "keeps event ingestion and lists on their version-specific controllers" do
    {get: %w[/events], post: %w[/events /events/batch]}.each do |method, paths|
      paths.each do |path|
        %w[v1 v2].each do |version|
          expect(Rails.application.routes.recognize_path("/api/#{version}#{path}", method:)[:controller]).to eq("api/#{version}/events")
        end
      end
    end
  end

  it "keeps legacy event actions on v1 only" do
    [
      [:get, "/events/transaction.eu", "show"],
      [:get, "/events_enriched", "index_enriched"],
      [:post, "/events/estimate_fees", "estimate_fees"],
      [:post, "/events/estimate_instant_fees", "estimate_instant_fees"],
      [:post, "/events/batch_estimate_instant_fees", "batch_estimate_instant_fees"]
    ].each do |method, path, action|
      expect(Rails.application.routes.recognize_path("/api/v1#{path}", method:).slice(:controller, :action))
        .to eq(controller: "api/v1/events", action:)
      expect(Rails.application.routes.recognize_path("/api/v2#{path}", method:).slice(:controller, :action))
        .to eq(controller: "application", action: "not_found")
    end
  end

  it "routes plan-nested legacy paths to v1 controllers despite the greedy v2 plan code" do
    recognized = Rails.application.routes.recognize_path("/api/v2/plans/foo/charges", method: :get)

    expect(recognized[:controller]).to eq("api/v1/plans/charges")
    expect(recognized[:plan_code]).to eq("foo")
  end

  it "keeps the plan entitlement routes on the v1 controllers under /api/v1" do
    {
      [:get, "/plans/foo/entitlements"] => {controller: "api/v1/plans/entitlements", action: "index", plan_code: "foo"},
      [:post, "/plans/foo/entitlements"] => {controller: "api/v1/plans/entitlements", action: "create", plan_code: "foo"},
      [:patch, "/plans/foo/entitlements"] => {controller: "api/v1/plans/entitlements", action: "update", plan_code: "foo"},
      [:get, "/plans/foo/entitlements/seats.v2"] => {controller: "api/v1/plans/entitlements", action: "show", plan_code: "foo", code: "seats.v2"},
      [:delete, "/plans/foo/entitlements/seats.v2"] => {controller: "api/v1/plans/entitlements", action: "destroy", plan_code: "foo", code: "seats.v2"},
      [:delete, "/plans/foo/entitlements/seats.v2/privileges/max.v1"] => {
        controller: "api/v1/plans/entitlements/privileges", action: "destroy", plan_code: "foo", entitlement_code: "seats.v2", code: "max.v1"
      },
      # Feature and privilege codes may be "metadata" or end in "/metadata": the metadata routes must not take them.
      [:delete, "/plans/foo/entitlements/metadata"] => {controller: "api/v1/plans/entitlements", action: "destroy", plan_code: "foo", code: "metadata"},
      [:delete, "/plans/foo/entitlements/x/metadata"] => {controller: "api/v1/plans/entitlements", action: "destroy", plan_code: "foo", code: "x/metadata"},
      [:delete, "/plans/foo/entitlements/seats/privileges/metadata"] => {
        controller: "api/v1/plans/entitlements/privileges", action: "destroy", plan_code: "foo", entitlement_code: "seats", code: "metadata"
      },
      [:delete, "/plans/foo/metadata"] => {controller: "api/v1/plans/metadata", action: "destroy", plan_code: "foo"}
    }.each do |(method, path), expected|
      expect(Rails.application.routes.recognize_path("/api/v1#{path}", method:)).to eq(expected)
    end
  end

  it "routes the plan entitlement routes to the v2 controllers under /api/v2" do
    {
      [:get, "/plans/foo/entitlements"] => {controller: "api/v2/plans/entitlements", action: "index", plan_code: "foo"},
      [:post, "/plans/foo/entitlements"] => {controller: "api/v2/plans/entitlements", action: "create", plan_code: "foo"},
      [:patch, "/plans/foo/entitlements"] => {controller: "api/v2/plans/legacy_entitlements", action: "update", plan_code: "foo"},
      [:get, "/plans/foo/entitlements/seats.v2"] => {controller: "api/v2/plans/entitlements", action: "show", plan_code: "foo", code: "seats.v2"},
      [:delete, "/plans/foo/entitlements/seats.v2"] => {controller: "api/v2/plans/entitlements", action: "destroy", plan_code: "foo", code: "seats.v2"},
      [:delete, "/plans/foo/entitlements/seats.v2/privileges/max.v1"] => {
        controller: "api/v2/plans/legacy_entitlements", action: "destroy_privilege", plan_code: "foo", code: "seats.v2", privilege_code: "max.v1"
      }
    }.each do |(method, path), expected|
      expect(Rails.application.routes.recognize_path("/api/v2#{path}", method:)).to eq(expected)
    end
  end

  it "routes the plan entitlements collection POST to the native v2 controller under /api/v2" do
    expect(Rails.application.routes.recognize_path("/api/v2/plans/foo/entitlements", method: :post))
      .to eq(controller: "api/v2/plans/entitlements", action: "create", plan_code: "foo")
  end

  it "does not route the plan entitlements collection DELETE to the v1 plan destroy under /api/v2" do
    expect(Rails.application.routes.recognize_path("/api/v2/plans/foo/entitlements", method: :delete).slice(:controller, :action))
      .to eq(controller: "application", action: "not_found")
  end

  it "keeps charge paths ending in entitlements on v1 and metadata paths on v2 under /api/v2" do
    {
      [:delete, "/plans/foo/metadata/entitlements"] => {controller: "api/v2/plans/metadata", action: "destroy_key", plan_code: "foo", key: "entitlements"},
      [:delete, "/plans/p/charges/x/entitlements"] => {controller: "api/v1/plans/charges", action: "destroy", plan_code: "p", code: "x/entitlements"}
    }.each do |(method, path), expected|
      expect(Rails.application.routes.recognize_path("/api/v2#{path}", method:)).to eq(expected)
    end
  end

  it "routes plan metadata to v2 and keeps the v1 route on its controller, even for a code with a dot" do
    [:post, :patch, :put, :delete].each do |method|
      expect(Rails.application.routes.recognize_path("/api/v2/plans/foo.bar/metadata", method:))
        .to include(controller: "api/v2/plans/metadata", plan_code: "foo.bar")
      expect(Rails.application.routes.recognize_path("/api/v1/plans/foo.bar/metadata", method:))
        .to include(controller: "api/v1/plans/metadata", plan_code: "foo.bar")
    end

    expect(Rails.application.routes.recognize_path("/api/v2/plans/foo/metadata/crm_id", method: :delete))
      .to include(controller: "api/v2/plans/metadata", action: "destroy_key", plan_code: "foo", key: "crm_id")
  end

  it "reads a metadata key containing a dot whole" do
    expect(Rails.application.routes.recognize_path("/api/v2/plans/foo/metadata/app.version", method: :delete))
      .to include(controller: "api/v2/plans/metadata", action: "destroy_key", plan_code: "foo", key: "app.version")
  end

  it "keeps the native metadata scope ahead of the entitlement and charge routes" do
    %w[entitlements charges fixed_charges].each do |key|
      expect(Rails.application.routes.recognize_path("/api/v2/plans/foo/metadata/#{key}", method: :delete))
        .to include(controller: "api/v2/plans/metadata", action: "destroy_key", plan_code: "foo", key:)
    end

    {
      [:patch, "charges"] => "api/v1/plans/charges",
      [:patch, "fixed_charges"] => "api/v1/plans/fixed_charges",
      [:delete, "entitlements"] => "api/v2/plans/entitlements"
    }.each do |(method, resource), controller|
      expect(Rails.application.routes.recognize_path("/api/v2/plans/foo/#{resource}/metadata", method:))
        .to include(controller:, plan_code: "foo", code: "metadata")
    end

    expect(Rails.application.routes.recognize_path("/api/v1/plans/foo/entitlements/metadata", method: :delete))
      .to include(controller: "api/v1/plans/entitlements", action: "destroy", plan_code: "foo", code: "metadata")
  end

  it "keeps customer-nested paths on their shared controllers" do
    recognized = Rails.application.routes.recognize_path("/api/v2/customers/customer/credit_notes", method: :get)

    expect(recognized[:controller]).to eq("api/v2/customers/credit_notes")
    expect(recognized[:customer_external_id]).to eq("customer")
  end

  it "routes customer CRUD to v2 without changing v1" do
    {
      get: %w[/customers /customers/customer.eu],
      post: %w[/customers],
      put: %w[/customers/customer.eu],
      patch: %w[/customers/customer.eu],
      delete: %w[/customers/customer.eu]
    }.each do |method, paths|
      paths.each do |path|
        recognized = Rails.application.routes.recognize_path("/api/v2#{path}", method:)

        expect(recognized[:controller]).to eq("api/v2/customers")
      end
    end

    expect(Rails.application.routes.recognize_path("/api/v1/customers", method: :post)[:controller]).to eq("api/v1/customers")
  end

  it "routes billable metric CRUD to v2 without changing v1" do
    {
      get: %w[/billable_metrics /billable_metrics/api.requests],
      post: %w[/billable_metrics],
      put: %w[/billable_metrics/api.requests],
      patch: %w[/billable_metrics/api.requests],
      delete: %w[/billable_metrics/api.requests]
    }.each do |method, paths|
      paths.each do |path|
        recognized = Rails.application.routes.recognize_path("/api/v2#{path}", method:)
        expect(recognized[:controller]).to eq("api/v2/billable_metrics")
        expect(recognized[:code]).to eq("api.requests") if path.end_with?("api.requests")
        expect(Rails.application.routes.recognize_path("/api/v1#{path}", method:)[:controller]).to eq("api/v1/billable_metrics")
      end
    end
  end

  it "does not route billable metric expression evaluation to v1 under v2" do
    path = "/billable_metrics/evaluate_expression"
    expect(Rails.application.routes.recognize_path("/api/v2#{path}", method: :post))
      .to include(controller: "application", action: "not_found")
    expect(Rails.application.routes.recognize_path("/api/v1#{path}", method: :post))
      .to include(controller: "api/v1/billable_metrics", action: "evaluate_expression")
  end

  it "routes billing entity endpoints to v2 without changing v1" do
    {
      get: %w[/billing_entities /billing_entities/entity.eu],
      post: %w[/billing_entities],
      put: %w[/billing_entities/entity.eu],
      patch: %w[/billing_entities/entity.eu]
    }.each do |method, paths|
      paths.each do |path|
        expect(Rails.application.routes.recognize_path("/api/v2#{path}", method:)[:controller]).to eq("api/v2/billing_entities")
      end
    end

    expect(Rails.application.routes.recognize_path("/api/v1/billing_entities", method: :post)[:controller]).to eq("api/v1/billing_entities")
  end

  it "routes organization endpoints to v2 without changing v1" do
    %i[get put].each do |method|
      expect(Rails.application.routes.recognize_path("/api/v2/organizations", method:)[:controller]).to eq("api/v2/organizations")
      expect(Rails.application.routes.recognize_path("/api/v1/organizations", method:)[:controller]).to eq("api/v1/organizations")
    end
  end

  it "routes tax endpoints to the v2 controller" do
    {
      get: %w[/api/v2/taxes /api/v2/taxes/vat.eu],
      post: %w[/api/v2/taxes],
      put: %w[/api/v2/taxes/vat.eu],
      patch: %w[/api/v2/taxes/vat.eu],
      delete: %w[/api/v2/taxes/vat.eu]
    }.each do |method, paths|
      paths.each do |path|
        recognized = Rails.application.routes.recognize_path(path, method:)

        expect(recognized[:controller]).to eq("api/v2/taxes")
      end
    end
  end

  it "routes fee endpoints to the v2 controller" do
    id = SecureRandom.uuid

    {
      get: ["/api/v2/fees", "/api/v2/fees/#{id}"],
      put: ["/api/v2/fees/#{id}"],
      patch: ["/api/v2/fees/#{id}"],
      delete: ["/api/v2/fees/#{id}"]
    }.each do |method, paths|
      paths.each do |path|
        expect(Rails.application.routes.recognize_path(path, method:)[:controller]).to eq("api/v2/fees")
      end
    end
  end

  it "routes credit note actions to v2 while preserving the v1 controller" do
    id = SecureRandom.uuid
    paths = {
      get: ["/api/v2/credit_notes", "/api/v2/credit_notes/#{id}"],
      post: ["/api/v2/credit_notes", "/api/v2/credit_notes/estimate", "/api/v2/credit_notes/#{id}/download_pdf", "/api/v2/credit_notes/#{id}/download_xml", "/api/v2/credit_notes/#{id}/resend_email"],
      put: ["/api/v2/credit_notes/#{id}", "/api/v2/credit_notes/#{id}/void"],
      patch: ["/api/v2/credit_notes/#{id}"]
    }

    paths.each do |method, urls|
      urls.each do |url|
        expect(Rails.application.routes.recognize_path(url, method:)[:controller]).to eq("api/v2/credit_notes")
      end
    end

    expect(Rails.application.routes.recognize_path("/api/v1/credit_notes", method: :get)[:controller]).to eq("api/v1/credit_notes")
  end

  it "routes credit-note metadata actions to v2 and keeps unsupported actions out of v1 fallback" do
    id = SecureRandom.uuid

    [
      [:post, "/api/v2/credit_notes/#{id}/metadata"],
      [:patch, "/api/v2/credit_notes/#{id}/metadata"],
      [:delete, "/api/v2/credit_notes/#{id}/metadata"],
      [:delete, "/api/v2/credit_notes/#{id}/metadata/key"]
    ].each do |method, path|
      recognized = Rails.application.routes.recognize_path(path, method:)
      expect(recognized[:controller]).to eq("api/v2/credit_notes/metadata")
    end

    unsupported = Rails.application.routes.recognize_path("/api/v2/credit_notes/#{id}/download", method: :post)
    expect(unsupported.slice(:controller, :action)).to eq(controller: "application", action: "not_found")
    expect(Rails.application.routes.recognize_path("/api/v1/credit_notes/#{id}/download", method: :post)[:controller])
      .to eq("api/v1/credit_notes")

    beta_fallback = Rails.application.routes.recognize_path("/api/v2/add_ons", method: :get)
    expect(beta_fallback[:controller]).to eq("api/v1/add_ons")
  end

  it "routes the invoice payment URL to its v2 controller" do
    expect(Rails.application.routes.recognize_path("/api/v2/invoices/#{SecureRandom.uuid}/payment_url", method: :post)[:controller])
      .to eq("api/v2/invoices/payment_urls")
  end

  it "routes catalog invoice endpoints to the v2 controller" do
    id = SecureRandom.uuid

    [
      [:get, "/api/v2/invoices"],
      [:get, "/api/v2/invoices/#{id}"],
      [:post, "/api/v2/invoices/#{id}/void"],
      [:post, "/api/v2/invoices/#{id}/download_pdf"],
      [:post, "/api/v2/invoices/#{id}/resend_email"],
      [:post, "/api/v2/invoices/#{id}/retry_taxes"],
      [:post, "/api/v2/invoices/#{id}/retry_payment"],
      [:put, "/api/v2/invoices/#{id}/refresh"],
      [:put, "/api/v2/invoices/#{id}/finalize"],
      [:put, "/api/v2/invoices/#{id}"],
      [:patch, "/api/v2/invoices/#{id}"],
      [:delete, "/api/v2/invoices/#{id}"],
      [:post, "/api/v2/invoices/#{id}/lose_dispute"]
    ].each do |method, path|
      expect(Rails.application.routes.recognize_path(path, method:)[:controller]).to eq("api/v2/invoices")
    end
  end

  it "routes a customer external id containing a dot, as v2 contracts do" do
    recognized = Rails.application.routes.recognize_path("/api/v2/customers/acme.eu/invoices", method: :get)

    expect(recognized).to include(controller: "api/v2/customers/invoices", customer_external_id: "acme.eu")
  end

  it "routes a contract privilege removal ahead of the greedy feature code" do
    expect(Rails.application.routes.recognize_path("/api/v2/contracts/ct.eu/entitlements", method: :patch))
      .to eq(controller: "api/v2/contracts/legacy_entitlements", action: "update", external_id: "ct.eu")
    expect(Rails.application.routes.recognize_path("/api/v2/contracts/ct.eu/entitlements/seats.v2/privileges/max.admins", method: :delete))
      .to eq(controller: "api/v2/contracts/legacy_entitlements", action: "destroy_privilege", external_id: "ct.eu", code: "seats.v2", privilege_code: "max.admins")
    expect(Rails.application.routes.recognize_path("/api/v2/contracts/ct.eu/entitlements/seats.v2", method: :delete))
      .to eq(controller: "api/v2/contracts/entitlements", action: "destroy", external_id: "ct.eu", code: "seats.v2")
  end

  it "routes a contract entitlement read with a dotted feature code whole" do
    expect(Rails.application.routes.recognize_path("/api/v2/contracts/ct.eu/entitlements/seats.v2", method: :get))
      .to eq(controller: "api/v2/contracts/entitlements", action: "show", external_id: "ct.eu", code: "seats.v2")
    expect(Rails.application.routes.recognize_path("/api/v2/contracts/ct.eu/entitlements", method: :get))
      .to eq(controller: "api/v2/contracts/entitlements", action: "index", external_id: "ct.eu")
    expect(Rails.application.routes.recognize_path("/api/v2/contracts/ct.eu/entitlements", method: :post))
      .to eq(controller: "api/v2/contracts/entitlements", action: "create", external_id: "ct.eu")
  end

  it "routes a contract wallet transaction create to its v2 controller, whatever the wallet code" do
    %w[ai.credits alerts transactions].each do |wallet_code|
      expect(Rails.application.routes.recognize_path("/api/v2/contracts/ct.eu/wallets/#{wallet_code}/transactions", method: :post))
        .to eq(controller: "api/v2/contract_wallets/transactions", action: "create", contract_external_id: "ct.eu", wallet_code:)
    end
  end

  it "routes the customer invoice list to the v2 controller" do
    recognized = Rails.application.routes.recognize_path("/api/v2/customers/cus_1/invoices", method: :get)

    expect(recognized[:controller]).to eq("api/v2/customers/invoices")
  end

  it "routes top-level payment endpoints to v2 without changing v1" do
    {
      get: ["/payments", "/payments/#{SecureRandom.uuid}"],
      post: ["/payments"]
    }.each do |method, paths|
      paths.each do |path|
        expect(Rails.application.routes.recognize_path("/api/v2#{path}", method:)[:controller]).to eq("api/v2/payments")
        expect(Rails.application.routes.recognize_path("/api/v1#{path}", method:)[:controller]).to eq("api/v1/payments")
      end
    end
  end

  it "routes top-level payment request endpoints to v2 without changing v1" do
    {
      get: ["/payment_requests", "/payment_requests/#{SecureRandom.uuid}"],
      post: ["/payment_requests"]
    }.each do |method, paths|
      paths.each do |path|
        expect(Rails.application.routes.recognize_path("/api/v2#{path}", method:)[:controller]).to eq("api/v2/payment_requests")
        expect(Rails.application.routes.recognize_path("/api/v1#{path}", method:)[:controller]).to eq("api/v1/payment_requests")
      end
    end
  end

  it "routes customer payment endpoints to their controllers" do
    {
      [:get, "/api/v2/customers/cus_1/payments"] => "api/v2/customers/payments",
      [:get, "/api/v2/customers/cus_1/payment_requests"] => "api/v2/customers/payment_requests",
      [:post, "/api/v2/customers/cus_1/checkout_url"] => "api/v2/customers/checkout_urls",
      [:get, "/api/v2/customers/cus_1/payment_methods"] => "api/v2/customers/payment_methods",
      [:delete, "/api/v2/customers/cus_1/payment_methods/pm_1"] => "api/v2/customers/payment_methods",
      [:put, "/api/v2/customers/cus_1/payment_methods/pm_1/set_as_default"] => "api/v2/customers/payment_methods"
    }.each do |(method, path), controller|
      expect(Rails.application.routes.recognize_path(path, method:)[:controller]).to eq(controller)
    end
  end

  it "routes payment receipt endpoints to the v2 controller" do
    id = SecureRandom.uuid

    {
      get: ["/api/v2/payment_receipts", "/api/v2/payment_receipts/#{id}"],
      post: ["/api/v2/payment_receipts/#{id}/resend_email"]
    }.each do |method, paths|
      paths.each do |path|
        expect(Rails.application.routes.recognize_path(path, method:)[:controller]).to eq("api/v2/payment_receipts")
      end
    end
  end

  it "routes webhook endpoint endpoints to the v2 controller" do
    id = SecureRandom.uuid

    {
      get: ["/api/v2/webhook_endpoints", "/api/v2/webhook_endpoints/#{id}"],
      post: ["/api/v2/webhook_endpoints"],
      put: ["/api/v2/webhook_endpoints/#{id}"],
      patch: ["/api/v2/webhook_endpoints/#{id}"],
      delete: ["/api/v2/webhook_endpoints/#{id}"]
    }.each do |method, paths|
      paths.each do |path|
        expect(Rails.application.routes.recognize_path(path, method:)[:controller]).to eq("api/v2/webhook_endpoints")
      end
    end
  end
end
