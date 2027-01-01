# frozen_string_literal: true

module Contracts
  # Records a new agreement. The plan is optional by design: a plan-less
  # contract prices through directly attached rate cards, so it is created as
  # a draft or with a future start, while cards can still be added. The contract is
  # active when its start has arrived, pending when it starts in the future
  # — lifecycle state lives in the status, the dates only carry the window.
  # A draft stays a draft whatever its start date, until it is published.
  # The contract follows its plan unless sync_from_plan is false: it then keeps
  # its own copy of everything the plan has, and takes nothing from it afterwards.
  class CreateService < BaseService
    include CustomerTimezone
    include SettingsResolvable
    include ::Entitlement::Concerns::OwnerLockConcern

    Result = BaseResult[:contract, :payment_method]

    def initialize(organization:, params:)
      @organization = organization
      @params = params.to_h.with_indifferent_access
      super
    end

    def call
      # The API is closed by then: this refuses a caller that started before the deletion request.
      return result.forbidden_failure!(code: "organization_pending_deletion") if organization.pending_deletion?
      return result.not_found_failure!(resource: "customer") unless customer

      if params[:plan_code].present? && catalog_plan.nil?
        return result.not_found_failure!(resource: "plan")
      end

      # A null one means omitted, as the status. Without a plan there is nothing to follow.
      if !params[:sync_from_plan].nil? && (requested_sync_from_plan.nil? || (requested_sync_from_plan && catalog_plan.nil?))
        return result.single_validation_failure!(field: :sync_from_plan, error_code: "value_is_invalid")
      end

      # Date columns: a malformed value would silently cast to nil instead of
      # failing, so formats are rejected explicitly.
      %i[billing_anchor_date started_at ended_at].each do |field|
        if params[field].present? && !Utils::Datetime.valid_format?(params[field])
          return result.single_validation_failure!(field:, error_code: "value_is_invalid")
        end
      end

      # Only a draft is chosen by the caller: the start date decides between
      # pending and active. A null status means omitted, as SDKs send every
      # optional field.
      if !params[:status].nil? && !draft?
        return result.single_validation_failure!(field: :status, error_code: "value_is_invalid")
      end

      # started_at defaults to the creation time, so a draft without one would
      # bill from its creation once published.
      if draft? && params[:started_at].blank?
        return result.single_validation_failure!(field: :started_at, error_code: "value_is_mandatory")
      end

      # A window that already closed cannot be created: nothing would ever
      # terminate it, leaving a zombie active contract.
      if params[:ended_at].present? && ended_at_in_customer_timezone <= Time.current
        return result.single_validation_failure!(field: :ended_at, error_code: "already_ended")
      end

      if (failure = settings_references_failure)
        return failure
      end

      if (failure = connections_failure)
        return failure
      end

      started_at = params[:started_at].present? ? started_at_in_customer_timezone : Time.current

      # Cards are added to a draft or pending contract only, so a plan-less
      # contract created active could never be priced.
      if catalog_plan.nil? && !draft? && started_at <= Time.current
        return result.single_validation_failure!(field: :status, error_code: "value_is_mandatory")
      end

      ActiveRecord::Base.transaction do
        Customers::LockService.call!(customer:, scope: :billing_schedule) do
          lock_plan_for_contract!(synced: sync_from_plan?) if catalog_plan

          # Compared on the locked plan. A null currency means omitted, as the status.
          if catalog_plan && !params[:currency].nil? && params[:currency] != catalog_plan.currency
            result.single_validation_failure!(field: :currency, error_code: "currency_does_not_match").raise_if_error!
          end

          # One live agreement per external id. Replacement flows (upgrade,
          # downgrade, renewal) will create their pending sibling explicitly when
          # they exist; a blind second create is a mistake, not a replacement.
          # Checked under the lock: the unique index is per status, so it misses
          # a draft racing an active contract. Two customers can still race.
          if organization.contracts.where(status: Contract::LIVE_STATUSES, external_id: params[:external_id]).exists?
            result.single_validation_failure!(field: :external_id, error_code: "value_already_exists").raise_if_error!
          end

          contract = organization.contracts.new(
            customer:,
            catalog_plan:,
            sync_from_plan: (sync_from_plan? if catalog_plan),
            external_id: params[:external_id],
            code: params[:code],
            name: params[:name],
            billing_anchor_date: params[:billing_anchor_date],
            started_at:,
            ended_at: ended_at_in_customer_timezone,
            status: draft? ? :draft : :pending
          )
          apply_settings(contract)
          # Another request may have set the customer's currency since it was loaded.
          customer.lock!("FOR NO KEY UPDATE") if customer.currency.nil?
          contract.currency = currency_for(contract)
          contract.save!
          # As for subscriptions, a customer without a currency takes its first contract's. Another one keeps its own.
          Customers::UpdateCurrencyService.call!(customer:, currency: contract.currency)
          InvoiceCustomSections::AttachToResourceService.call!(resource: contract, params:)
          Contracts::ApplyTaxesService.call!(contract:, tax_codes:) unless tax_codes.nil?
          BillingObjectConnections::AttachToResourceService.call!(resource: contract, params:)

          if contract.catalog_plan
            Contracts::MaterializeEntitlementsService.call!(contract:) unless contract.sync_from_plan?
            # Activation initializes the clocks itself when the contract is due.
            reset_billing_clock = !contract.activation_due?(at: Time.current)
            Contracts::MaterializeRateCardsService.call!(contract:, reset_billing_clock:)
            Contracts::MaterializeWalletsService.call!(contract:) if organization.catalog_wallets_enabled?
          end
          result.contract = contract
          Utils::ActivityLog.produce_after_commit(contract, "contract.created")
          SendWebhookJob.perform_after_commit("contract.created", contract)
          timestamp = Time.current
          Contracts::ActivateService.call!(contract:, timestamp:) if contract.activation_due?(at: timestamp)
        end
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue ActiveRecord::RecordNotUnique => e
      if violated_unique_index(e) == "index_contracts_on_live_external_id"
        result.single_validation_failure!(field: :external_id, error_code: "value_already_exists")
      else
        unique_index_failure!(e, "index_contracts_on_organization_id_external_id_code" => :code)
      end
    rescue BaseService::FailedResult => e
      e.result
    rescue BaseLockService::FailedToAcquireLock => e
      result.lock_acquisition_failure!(message: e.message, error: e)
    end

    private

    attr_reader :organization, :params

    def customer
      @customer ||= organization.customers.find_by(external_id: params[:external_customer_id])
    end

    def catalog_plan
      @catalog_plan ||= organization.catalog_plans.find_by(code: params[:plan_code])
    end

    def sync_from_plan?
      requested_sync_from_plan != false
    end

    def tax_codes
      if !params[:tax_codes].nil? || catalog_plan.nil? || sync_from_plan?
        params[:tax_codes]
      else
        plan_tax_codes
      end
    end

    # The customer's currency is only a default, for a contract without a plan nor a requested currency.
    def currency_for(contract)
      return catalog_plan.currency if catalog_plan
      return params[:currency] unless params[:currency].nil?

      customer.currency || contract.applicable_billing_entity.default_currency
    end

    def draft?
      params[:status] == "draft"
    end

    # Read through the CustomerTimezone suffix: a datetime without an offset
    # means the customer's wall clock, not the application's —
    # String#in_time_zone parses a naive value in the customer's zone and
    # respects explicit offsets. Nil when the param is absent.
    def started_at
      params[:started_at].presence
    end

    def ended_at
      params[:ended_at].presence
    end
  end
end
