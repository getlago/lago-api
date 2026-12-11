# frozen_string_literal: true

Rails.application.routes.draw do
  if ENV["LAGO_SIDEKIQ_WEB"] == "true"
    mount Sidekiq::Web, at: "/sidekiq" if defined?(Sidekiq::Web)
    mount Sidekiq::Prometheus::Exporter, at: "/sidekiq/prometheus/metrics" if defined? Sidekiq::Prometheus::Exporter
  end
  mount Karafka::Web::App, at: "/karafka" if ENV["LAGO_KARAFKA_WEB"]
  mount GraphiQL::Rails::Engine, at: "/graphiql", graphql_path: "/graphql" if Rails.env.development?
  mount Yabeda::Prometheus::Exporter, at: "/metrics"
  mount ActionCable.server, at: "/cable"

  post "/graphql", to: "graphql#execute"

  # Health Check status
  get "/health", to: "application#health"
  get "/ready", to: "application#ready"

  get "/documents/:signed_id/*filename", to: "documents#show", as: :document

  namespace :api do
    namespace :v1 do
      resources :activity_logs, param: :activity_id, only: %i[index show]
      resources :api_logs, param: :request_id, only: %i[index show]
      resources :security_logs, param: :log_id, only: %i[index show]
      get :events_enriched, to: "events#index_enriched"
      resources :events, only: %i[create show index], constraints: {id: /[^\/]+/} do
        post :batch, on: :collection
        post :estimate_fees, on: :collection
        post :estimate_instant_fees, on: :collection
        post :batch_estimate_instant_fees, on: :collection
      end
      # v1 only: the RSA public key verifies jwt webhooks, which native v2 endpoints do not use.
      resources :webhooks, only: %i[] do
        get :public_key, on: :collection
        get :json_public_key, on: :collection
      end
      draw(:shared_api)
    end

    # Drawn first so version-specific routes win recognition; everything else on /api/v2
    # falls through to v1.
    namespace :v2 do
      resources :events, only: %i[index create] do
        post :batch, on: :collection
      end
      resources :billable_metrics, param: :code, code: /.*/, only: %i[index show create update destroy]
      resources :billing_entities, param: :code, constraints: {code: /[^\/]+/}, only: %i[index show create update]
      resources :payments, only: %i[index show create]
      resources :payment_requests, only: %i[index show create]
      get "/organizations", to: "organizations#show"
      put "/organizations", to: "organizations#update"
      resources :customers, param: :external_id, constraints: {external_id: /[^\/]+/}, only: %i[index show create update destroy] do
        scope module: :customers do
          post :checkout_url, to: "checkout_urls#create"
          resources :invoices, only: :index
          resources :credit_notes, only: :index
          resources :payments, only: :index
          resources :payment_requests, only: :index
          resources :payment_methods, only: %i[index destroy] do
            put :set_as_default, on: :member
          end
        end
      end
      resources :taxes, param: :code, code: /.*/, only: %i[index show create update destroy]
      resources :products, param: :code, code: /.*/, only: %i[index show create update destroy] do
        resources :filters, param: :code, code: /.*/, only: %i[index show create update destroy], controller: "products/filters"
      end
      resources :product_categories, param: :code, code: /.*/, only: %i[index show create update destroy]
      # Every privilege action is native, nested here so the greedy feature code does not swallow it.
      # The routes with a privilege code are drawn first, so a code that ends with `privileges` is not
      # read as a feature code by the index.
      resources :features, param: :code, code: /.*/, only: %i[index show create update destroy] do
        resources :privileges, only: %i[show update destroy], param: :code, controller: "features/privileges"
        resources :privileges, only: %i[index create], controller: "features/privileges"
      end
      resources :rate_cards, param: :code, code: /.*/, only: %i[index show create update destroy] do
        resources :rates, param: :code, code: /.*/, only: %i[index show create update destroy], controller: "rate_cards/rates"
      end
      resources :plans, param: :code, code: /.*/, only: %i[index show create update] do
        resources :applied_rate_cards, param: :code, code: /.*/, only: %i[index create show update destroy], controller: "plan_rate_cards" do
          scope module: :plan_rate_cards do
            resources :rate_phases, param: :code, code: /.*/, only: %i[index create update destroy]
          end
        end
        # The phase 1 privilege destroy is drawn before the value destroy, so `.../seats/privileges/values/max` stays
        # the removal of privilege `values/max`. A phase 2 feature code containing `/privileges/`, or a phase 2
        # privilege code containing `privileges/`, reaches it instead (`seats/values/privileges/max` is privilege `max`
        # of feature `seats/values`).
        resources :entitlements, only: [], param: :code, code: /.*/, controller: "plans/legacy_entitlements" do
          delete "privileges/:privilege_code", action: :destroy_privilege, on: :member, privilege_code: /.*/
        end
        # The grant (collection POST) and the value update and removal. Drawn before the phase 1 entitlement routes,
        # the merge and the wallets: the greedy :plan_code would read a privilege code `entitlements` or `wallets/...`
        # as theirs. The rate cards stay first. Drawn before the greedy :code destroy too, so a phase 1 feature code
        # containing `/values/` reaches the value destroy.
        resources :entitlements, param: :feature_code, feature_code: /.*/, only: %i[create], controller: "plans/entitlements" do
          match "values/:privilege_code", action: :update_value, on: :member, via: %i[put patch], privilege_code: /.*/
          delete "values/:privilege_code", action: :destroy_value, on: :member, privilege_code: /.*/
        end
        # Ahead of the legacy nested routes: every entitlement action is native. The phase 1 writes (merge,
        # privilege destroy) are served by the legacy controller.
        resources :entitlements, only: %i[index show destroy], param: :code, code: /.*/, controller: "plans/entitlements"
        patch :entitlements, controller: "plans/legacy_entitlements", action: :update
        # The route with an alert code is drawn first, so an alert coded `alerts` is not read as a
        # wallet code by the index.
        resources :wallets, param: :code, code: /.*/, only: %i[index create show update destroy], controller: "plan_wallets" do
          scope module: :plan_wallets do
            resources :alerts, param: :code, code: /.*/, only: %i[show update destroy]
            resources :alerts, only: %i[index create]
          end
        end
        draw(:plan_nested_api)
        # Drawn after the nested charge and entitlement routes (their codes are greedy), and before the entitlements catch-all below.
        scope module: :plans do
          resource :metadata, only: %i[create update destroy] do
            delete ":key", action: :destroy_key, on: :member, constraints: {key: /[^\/]+/}
          end
        end
        # Without it, the fallback's greedy DELETE /plans/:code would destroy a plan coded "{code}/entitlements" through v1.
        # Drawn last so the greedy :plan_code does not take charge or metadata paths ending in "entitlements".
        delete :entitlements, to: "/application#not_found"
      end
      # The constraint mirrors v1: without it, an external id containing a
      # dot is truncated at the format separator.
      resources :contracts, only: %i[index show create update], param: :external_id, constraints: {external_id: /[^\/]+/} do
        get :current_usage, on: :member, to: "contracts/usage#current"
        post :publish, on: :member
        resources :alerts, param: :code, code: /.*/, only: %i[index show create update destroy], controller: "contracts/alerts"
        get :entitlements, on: :member, to: "contracts/entitlements#index"
        post :entitlements, on: :member, to: "contracts/entitlements#create"
        # The constraint keeps a dotted feature code whole instead of reading its suffix as a format.
        get "entitlements/:code", on: :member, to: "contracts/entitlements#show", constraints: {code: /.*/}
        patch :entitlements, on: :member, to: "contracts/legacy_entitlements#update"
        # Drawn before the feature removal, so that the greedy feature code does not swallow the privilege path.
        delete "entitlements/:code/privileges/:privilege_code", on: :member, to: "contracts/legacy_entitlements#destroy_privilege",
          constraints: {code: /.*/, privilege_code: /.*/}
        # Sets one privilege value; drawn with codes as greedy as the privilege removal's.
        match "entitlements/:code/values/:privilege_code", via: %i[put patch], on: :member, to: "contracts/entitlements#update_value",
          constraints: {code: /.*/, privilege_code: /.*/}
        # Resets one privilege value to the plan; drawn before the feature removal, like the privilege removal.
        delete "entitlements/:code/values/:privilege_code", on: :member, to: "contracts/entitlements#destroy_value",
          constraints: {code: /.*/, privilege_code: /.*/}
        delete "entitlements/:code", on: :member, to: "contracts/entitlements#destroy", constraints: {code: /.*/}
        resources :applied_rate_cards, param: :code, code: /.*/, only: %i[index create show update destroy], controller: "contract_rate_cards" do
          scope module: :contract_rate_cards do
            resources :rate_phases, param: :code, code: /.*/, only: %i[index create update destroy]
          end
        end
        # The route with an alert code is drawn first, so an alert coded `alerts` is not read as a
        # wallet code by the index.
        resources :wallets, param: :code, code: /.*/, only: %i[index create show update destroy], controller: "contract_wallets" do
          scope module: :contract_wallets do
            resources :alerts, param: :code, code: /.*/, only: %i[show update destroy]
            resources :alerts, only: %i[index create]
            # Drawn before the wallet routes, so a path that ends with `transactions` is not read as a wallet code.
            resources :transactions, only: %i[index show create] do
              post :void, on: :member
            end
            resources :consumptions, only: %i[index]
          end
        end
      end
      # A contract is never destroyed — DELETE ends its lifecycle, the same
      # idiom subscriptions follow.
      delete "/contracts/:external_id", to: "contracts#terminate", constraints: {external_id: /[^\/]+/}
      resources :invoices, only: %i[index show update destroy] do
        post :void, on: :member
        post :lose_dispute, on: :member
        post :download_pdf, on: :member
        post :resend_email, on: :member
        post :retry_taxes, on: :member
        post :retry_payment, on: :member
        post :payment_url, on: :member, to: "invoices/payment_urls#create"
        put :refresh, on: :member
        put :finalize, on: :member
      end
      resources :credit_notes, only: %i[index show create update] do
        post :download_pdf, on: :member
        post :download_xml, on: :member
        post :resend_email, on: :member
        put :void, on: :member
        post :estimate, on: :collection
        scope module: :credit_notes do
          resource :metadata, only: %i[create update destroy] do
            delete ":key", action: :destroy_key, on: :member
          end
        end
      end
      resources :fees, only: %i[index show update destroy]
      resources :payment_receipts, only: %i[index show] do
        post :resend_email, on: :member
      end
      resources :webhook_endpoints, only: %i[index show create update destroy]
      # The v2 log endpoints have their own route here and a matching v1 route
      # above, rather than a shared definition, so each version maps to its own
      # controller (v2 for the cursor pagination and v2 error body).
      resources :activity_logs, param: :activity_id, only: %i[index show]
      resources :api_logs, param: :request_id, only: %i[index show]
      resources :security_logs, param: :log_id, only: %i[index show]
      # An invoice route v2 does not serve is unknown on v2, not a v1 fallback.
      match "invoices(/*path)", to: "/application#not_found", via: :all
      match "billable_metrics(/*path)", to: "/application#not_found", via: :all
      # Credit-note paths are native v2 only when explicitly routed above. Do not
      # let unsupported actions fall through to their v1 beta equivalents.
      match "credit_notes(/*path)", to: "/application#not_found", via: :all
      match "agent_storefronts(/*path)", to: "/application#not_found", via: :all
      match "agents(/*path)", to: "/application#not_found", via: :all
    end

    namespace :v2, module: :v1 do
      draw(:shared_api)
    end
  end
  resources :webhooks, only: [] do
    post "stripe/:organization_id", to: "webhooks#stripe", on: :collection, as: :stripe

    post "cashfree/:organization_id", to: "webhooks#cashfree", on: :collection, as: :cashfree
    post "flutterwave/:organization_id", to: "webhooks#flutterwave", on: :collection, as: :flutterwave
    post "gocardless/:organization_id", to: "webhooks#gocardless", on: :collection, as: :gocardless
    post "adyen/:organization_id", to: "webhooks#adyen", on: :collection, as: :adyen
    post "moneyhash/:organization_id", to: "webhooks#moneyhash", on: :collection, as: :moneyhash
  end

  # The only admin route outside local environments, drawn when self-serve is on and its key is set; anything else
  # falls through to the 404 below, so self-hosted installs never expose it.
  post "admin/organizations/:id/activate",
    to: "admin/organization_activations#create",
    as: :admin_organization_activation,
    constraints: ->(_request) { Lago::SelfServe.enabled? && Lago::SelfServe.billing_accounts_key.present? }

  scope "agents/v1/:storefront_id", module: :agents, as: :agents do
    get "AUTH.md", to: "documents#auth", format: false
    post "auth/challenges", to: "auth#challenge"
    post "signup", to: "auth#signup"
    post "auth/token", to: "auth#token"
    post "auth/revoke", to: "auth#revoke"
    get "me", to: "auth#me"
    get "BILLING.md", to: "documents#billing", format: false
    post "billing/enroll", to: "billing#enroll"
    get "billing", to: "billing#show"
    post "billing/payments", to: "billing#pay"
    get "billing/payments/:id", to: "billing#payment"
    post "billing/free_credits", to: "billing#free_credits"
    post "claims/codes", to: "claims#create_code"
    get "claims", to: "claims#show"
    post "claims/start", to: "claims#start"
    post "claims/verify", to: "claims#verify"
  end

  if Rails.env.local?
    namespace :admin do
      resources :memberships, only: %i[create]
      resources :organizations, only: %i[update create] do
        post :link_sandbox, on: :member
      end
      resources :invoices do
        post :regenerate, on: :member
      end
    end
  end

  if Rails.env.development?
    namespace :dev_tools do
      get "/invoices/:id", to: "invoices#show"
      get "/payment_receipts/:id", to: "payment_receipts#show"
    end
  end

  match "*unmatched" => "application#not_found",
    :via => %i[get post put delete patch],
    :constraints => lambda { |req|
      req.path.exclude?("rails/active_storage")
    }
end
