# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::InvoiceResolver do
  let(:required_permission) { "invoices:view" }
  let(:customer) { create(:customer, organization:) }
  let(:invoice_subscription) { create(:invoice_subscription, invoice:) }
  let(:invoice) { create(:invoice, customer:, organization:, fees_amount_cents: 10) }
  let(:subscription) { invoice_subscription.subscription }
  let(:fee) do
    create(:fee, subscription:, invoice:, amount_cents: 10, properties: {
      from_datetime: Time.current.beginning_of_month,
      to_datetime: Time.current.end_of_month,
      charges_from_datetime: Time.current.beginning_of_month - 1.month,
      charges_to_datetime: Time.current.end_of_month - 1.month,
      fixed_charges_from_datetime: Time.current.beginning_of_month + 1.month,
      fixed_charges_to_datetime: Time.current.end_of_month + 1.month
    }, presentation_breakdowns: [build(:presentation_breakdown, organization:)])
  end
  let(:charge_with_display_keys) do
    create(:standard_charge, properties: {
      "amount" => "100",
      "presentation_group_keys" => [{"value" => "department", "options" => {"display_in_invoice" => true}}]
    })
  end
  let(:charge_fee) do
    create(:charge_fee, charge: charge_with_display_keys, subscription:, invoice:, amount_cents: 10, progressive_billing_credit_amount_cents: 7, properties: {
      from_datetime: Time.current.beginning_of_month,
      to_datetime: Time.current.end_of_month,
      charges_from_datetime: Time.current.beginning_of_month - 1.month,
      charges_to_datetime: Time.current.end_of_month - 1.month,
      fixed_charges_from_datetime: Time.current.beginning_of_month + 1.month,
      fixed_charges_to_datetime: Time.current.end_of_month + 1.month
    }, presentation_breakdowns: [build(:presentation_breakdown, organization:)])
  end
  let(:fixed_charge_fee) do
    create(:fixed_charge_fee, subscription:, invoice:, amount_cents: 10, properties: {
      from_datetime: Time.current.beginning_of_month,
      to_datetime: Time.current.end_of_month,
      charges_from_datetime: Time.current.beginning_of_month - 1.month,
      charges_to_datetime: Time.current.end_of_month - 1.month,
      fixed_charges_from_datetime: Time.current.beginning_of_month + 1.month,
      fixed_charges_to_datetime: Time.current.end_of_month + 1.month
    }, presentation_breakdowns: [build(:presentation_breakdown, organization:)])
  end
  let(:query) do
    <<~GQL
      query($id: ID!) {
        invoice(id: $id) {
          id
          number
          feesAmountCents
          couponsAmountCents
          creditNotesAmountCents
          prepaidCreditAmountCents
          refundableAmountCents
          creditableAmountCents
          paymentDisputeLosable
          paymentStatus
          status
          customer {
            id
            name
            deletedAt
          }
          appliedTaxes {
            taxCode
            taxName
            taxRate
            taxDescription
            amountCents
            amountCurrency
          }
          invoiceSubscriptions {
            fromDatetime
            toDatetime
            chargesFromDatetime
            chargesToDatetime
            subscription {
              id
            }
            fees {
              currency
              id
              itemType
              itemCode
              itemName
              charge { id billableMetric { code } }
              taxesRate
              taxesAmountCents
              trueUpFee { id }
              trueUpParentFee { id }
              units
              preciseUnitAmount
              progressiveBillingCreditAmountCents
              chargeFilter { invoiceDisplayName values }
              presentationBreakdowns { presentationBy units }
              appliedTaxes {
                taxCode
                taxName
                taxRate
                taxDescription
                amountCents
                amountCurrency
              }
              properties {
                fromDatetime
                toDatetime
              }
            }
          }
          subscriptions {
            id
          }
          fees {
            id
            itemType
            itemCode
            itemName
            properties {
              fromDatetime
              toDatetime
            }
            creditableAmountCents
            presentationBreakdowns { presentationBy units }
            charge {
              id
              billableMetric {
                code
                filters { key values }
              }
              filters { invoiceDisplayName values }
            }
            pricingUnitUsage {
              id
              amountCents
              conversionRate
              preciseAmountCents
              shortName
              unitAmountCents
              pricingUnit {
                id
                code
                name
                shortName
              }
            }
            walletTransaction {
              name
              walletName
            }
          }
        }
      }
    GQL
  end

  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:billable_metric) { create_default(:billable_metric) }
  let_it_be(:add_on) { create_default(:add_on) }
  let_it_be(:plan) { create_default(:plan) }
  let_it_be(:membership) { create_default(:membership) }

  before do
    fee
    charge_fee
    fixed_charge_fee
    invoice
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "invoices:view"

  it "returns a single invoice" do
    result = execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query:,
      variables: {
        id: invoice.id
      }
    )

    data = result["data"]["invoice"]

    expect(data["id"]).to eq(invoice.id)
    expect(data["number"]).to eq(invoice.number)
    expect(data["paymentStatus"]).to eq(invoice.payment_status)
    expect(data["paymentDisputeLosable"]).to eq(true)
    expect(data["status"]).to eq(invoice.status)
    expect(data["customer"]["id"]).to eq(customer.id)
    expect(data["customer"]["name"]).to eq(customer.name)
    expect(data["invoiceSubscriptions"][0]["subscription"]["id"]).to eq(subscription.id)

    subscription_fee = data["invoiceSubscriptions"][0]["fees"].find { |f| f["itemType"] == "subscription" }
    expect(subscription_fee["id"]).to eq(fee.id)
    expect(subscription_fee["properties"]["fromDatetime"]).to eq(Time.current.beginning_of_month.to_datetime.iso8601)
    expect(subscription_fee["properties"]["toDatetime"]).to eq(Time.current.end_of_month.to_datetime.iso8601)
    expect(subscription_fee["presentationBreakdowns"]).to eq([])
    expect(subscription_fee["progressiveBillingCreditAmountCents"]).to eq("0")

    charge_fee_result = data["invoiceSubscriptions"][0]["fees"].find { |f| f["itemType"] == "charge" }
    expect(charge_fee_result["id"]).to eq(charge_fee.id)
    expect(charge_fee_result["progressiveBillingCreditAmountCents"]).to eq("7")
    expect(charge_fee_result["properties"]["fromDatetime"]).to eq((Time.current.beginning_of_month - 1.month).to_datetime.iso8601)
    expect(charge_fee_result["properties"]["toDatetime"]).to eq((Time.current.end_of_month - 1.month).to_datetime.iso8601)
    expect(charge_fee_result["presentationBreakdowns"]).to eq([
      {"presentationBy" => {"department" => "engineering"}, "units" => "60.0"}
    ])

    fixed_charge_fee_result = data["invoiceSubscriptions"][0]["fees"].find { |f| f["itemType"] == "fixed_charge" }
    expect(fixed_charge_fee_result["id"]).to eq(fixed_charge_fee.id)
    expect(fixed_charge_fee_result["properties"]["fromDatetime"]).to eq((Time.current.beginning_of_month + 1.month).to_datetime.iso8601)
    expect(fixed_charge_fee_result["properties"]["toDatetime"]).to eq((Time.current.end_of_month + 1.month).to_datetime.iso8601)
    expect(fixed_charge_fee_result["presentationBreakdowns"]).to eq([])
    expect(fixed_charge_fee_result["progressiveBillingCreditAmountCents"]).to eq("0")
  end

  it "includes filters for the fee" do
    billable_metric_filter = create(:billable_metric_filter, key: "cloud", values: %w[aws gcp])
    charge_filter = create(:charge_filter, invoice_display_name: nil)
    charge_filter_value = create(:charge_filter_value, billable_metric_filter:, charge_filter:, values: ["aws"])

    fee.update!(charge_filter_id: charge_filter.id)

    result = execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query:,
      variables: {id: invoice.id}
    )

    fee_result = result["data"]["invoice"]["invoiceSubscriptions"][0]["fees"].find { |f| f["id"] == fee.id }
    expect(fee_result["chargeFilter"]["values"][billable_metric_filter.key]).to eq(charge_filter_value.values)
  end

  it "includes pricing unit usage when available" do
    pricing_unit = create(:pricing_unit, organization:)
    billable_metric = create(:billable_metric, organization:)
    charge = create(:standard_charge, billable_metric:, properties: {
      "amount" => "100",
      "presentation_group_keys" => [{"value" => "department", "options" => {"display_in_invoice" => true}}]
    })
    applied_pricing_unit = create(:applied_pricing_unit, pricing_unit:, conversion_rate: 2.5)

    pricing_unit_usage = build(
      :pricing_unit_usage,
      pricing_unit:,
      organization:,
      short_name: pricing_unit.short_name,
      conversion_rate: applied_pricing_unit.conversion_rate,
      amount_cents: 40,
      precise_amount_cents: 40.0,
      unit_amount_cents: 20
    )

    fee_with_usage = create(
      :fee,
      subscription:,
      invoice:,
      charge:,
      amount_cents: 100,
      organization:,
      pricing_unit_usage:,
      presentation_breakdowns: [build(:presentation_breakdown, organization:)]
    )

    result = execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query:,
      variables: {id: invoice.id}
    )

    fees = result["data"]["invoice"]["fees"]
    fee_data = fees.find { |f| f["id"] == fee_with_usage.id }

    expect(fee_data["pricingUnitUsage"]).to be_present
    expect(fee_data["pricingUnitUsage"]["amountCents"]).to eq(pricing_unit_usage.amount_cents.to_s)
    expect(fee_data["pricingUnitUsage"]["preciseAmountCents"]).to eq(pricing_unit_usage.precise_amount_cents)
    expect(fee_data["pricingUnitUsage"]["unitAmountCents"]).to eq(pricing_unit_usage.unit_amount_cents.to_s)
    expect(fee_data["pricingUnitUsage"]["conversionRate"]).to eq(pricing_unit_usage.conversion_rate)
    expect(fee_data["pricingUnitUsage"]["shortName"]).to eq(pricing_unit_usage.short_name)
    expect(fee_data["pricingUnitUsage"]["pricingUnit"]["code"]).to eq(pricing_unit.code)
    expect(fee_data["pricingUnitUsage"]["pricingUnit"]["name"]).to eq(pricing_unit.name)
    expect(fee_data["presentationBreakdowns"]).to eq([
      {"presentationBy" => {"department" => "engineering"}, "units" => "60.0"}
    ])
  end

  context "when invoice is not found" do
    it "returns an error" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: invoice.organization,
        permissions: required_permission,
        query:,
        variables: {
          id: "foo"
        }
      )

      expect_graphql_error(result:, message: "Resource not found")
    end
  end

  context "with a deleted billable metric" do
    let(:billable_metric) { create(:billable_metric, :deleted) }
    let(:billable_metric_filter) { create(:billable_metric_filter, :deleted, billable_metric:) }
    let(:charge_filter) do
      create(:charge_filter, :deleted, charge:, properties: {amount: "10"})
    end
    let(:charge_filter_value) do
      create(
        :charge_filter_value,
        :deleted,
        charge_filter:,
        billable_metric_filter:,
        values: [billable_metric_filter.values.first]
      )
    end
    let(:fee) do
      create(
        :charge_fee,
        subscription:,
        invoice:,
        charge_filter:,
        charge:,
        amount_cents: 10,
        presentation_breakdowns: [build(:presentation_breakdown, organization:)]
      )
    end

    let(:charge) do
      create(:standard_charge, :deleted, billable_metric:)
    end

    it "returns the invoice with the deleted resources" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query:,
        variables: {
          id: invoice.id
        }
      )

      data = result["data"]["invoice"]

      expect(data["id"]).to eq(invoice.id)
      expect(data["number"]).to eq(invoice.number)
      expect(data["paymentStatus"]).to eq(invoice.payment_status)
      expect(data["status"]).to eq(invoice.status)
      expect(data["customer"]["id"]).to eq(customer.id)
      expect(data["customer"]["name"]).to eq(customer.name)
      expect(data["invoiceSubscriptions"][0]["subscription"]["id"]).to eq(subscription.id)
      expect(data["invoiceSubscriptions"][0]["fees"]).to include(a_hash_including("id" => fee.id))
    end
  end

  context "with an add on invoice" do
    let(:invoice) { create(:invoice, customer:, organization:, fees_amount_cents: 10) }
    let(:add_on) { create(:add_on, organization:) }
    let(:fee) do
      create(
        :one_off_fee,
        invoice:,
        add_on:,
        properties: {
          "from_datetime" => "2026-08-05T00:00:00.000-07:00",
          "to_datetime" => "2026-08-05T23:59:59.999-07:00"
        },
        presentation_breakdowns: [build(:presentation_breakdown, organization:)]
      )
    end

    it "returns a single invoice" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query:,
        variables: {
          id: invoice.id
        }
      )

      data = result["data"]["invoice"]

      expect(data["id"]).to eq(invoice.id)
      expect(data["number"]).to eq(invoice.number)
      expect(data["paymentStatus"]).to eq(invoice.payment_status)
      expect(data["status"]).to eq(invoice.status)
      expect(data["customer"]["id"]).to eq(customer.id)
      expect(data["customer"]["name"]).to eq(customer.name)
      add_on_fee = data["fees"].find { |f| f["itemType"] == "add_on" }
      expect(add_on_fee).to include(
        "itemCode" => add_on.code,
        "itemName" => add_on.name
      )
      expect(add_on_fee["properties"]).to eq(
        "fromDatetime" => "2026-08-05T00:00:00+00:00",
        "toDatetime" => "2026-08-05T00:00:00+00:00"
      )
      expect(add_on_fee["presentationBreakdowns"]).to eq([])
    end

    it "preserves add-on calendar dates only below the single-invoice field" do
      mixed_query = <<~GQL
        query($id: ID!) {
          invoice(id: $id) {
            fees { id properties { fromDatetime toDatetime } }
          }
          invoices(limit: 5) {
            collection {
              id
              fees { id properties { fromDatetime toDatetime } }
            }
          }
        }
      GQL

      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: mixed_query,
        variables: {id: invoice.id}
      )

      detail_fee = result.dig("data", "invoice", "fees").find { |item| item["id"] == fee.id }
      collection_invoice = result.dig("data", "invoices", "collection").find { |item| item["id"] == invoice.id }
      collection_fee = collection_invoice["fees"].find { |item| item["id"] == fee.id }

      expect(detail_fee["properties"]).to eq(
        "fromDatetime" => "2026-08-05T00:00:00+00:00",
        "toDatetime" => "2026-08-05T00:00:00+00:00"
      )
      expect(collection_fee["properties"]).to eq(
        "fromDatetime" => "2026-08-05T00:00:00-07:00",
        "toDatetime" => "2026-08-05T23:59:59-07:00"
      )
    end

    context "with a deleted add_on" do
      let(:add_on) { create(:add_on, :deleted, organization:) }

      it "returns the invoice with the deleted resources" do
        result = execute_graphql(
          current_user: membership.user,
          current_organization: organization,
          permissions: required_permission,
          query:,
          variables: {
            id: invoice.id
          }
        )

        data = result["data"]["invoice"]

        expect(data["id"]).to eq(invoice.id)
        expect(data["number"]).to eq(invoice.number)
        expect(data["paymentStatus"]).to eq(invoice.payment_status)
        expect(data["status"]).to eq(invoice.status)
        expect(data["customer"]["id"]).to eq(customer.id)
        expect(data["customer"]["name"]).to eq(customer.name)
        add_on_fee = data["fees"].find { |f| f["itemType"] == "add_on" }
        expect(add_on_fee).to include(
          "itemCode" => add_on.code,
          "itemName" => add_on.name
        )
        expect(add_on_fee["presentationBreakdowns"]).to eq([])
      end
    end
  end

  context "with a deleted customer" do
    let(:customer) { create(:customer, :deleted, organization:) }

    it "returns the invoice with the deleted customer" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query:,
        variables: {
          id: invoice.id
        }
      )

      data = result["data"]["invoice"]

      expect(data["id"]).to eq(invoice.id)
      expect(data["number"]).to eq(invoice.number)
      expect(data["paymentStatus"]).to eq(invoice.payment_status)
      expect(data["status"]).to eq(invoice.status)
      expect(data["customer"]["id"]).to eq(customer.id)
      expect(data["customer"]["name"]).to eq(customer.name)
      expect(data["customer"]["deletedAt"]).to eq(customer.deleted_at.iso8601)
    end
  end

  context "with tax integrations" do
    let(:query) do
      <<~GQL
        query($id: ID!) {
          invoice(id: $id) { taxProviderId }
        }
      GQL
    end
    let(:anrok_customer) { create(:anrok_customer, customer:) }
    # Only one tax connection passes validation until several are allowed per customer.
    let(:avalara_customer) { build(:avalara_customer, customer:, is_default: false).tap { it.save!(validate: false) } }

    before do
      anrok_customer
      create(:integration_resource, integration: anrok_customer.integration, syncable: invoice, resource_type: :invoice, external_id: "anrok-id")
      create(:integration_resource, integration: avalara_customer.integration, syncable: invoice, resource_type: :invoice, external_id: "avalara-id")
    end

    def execute_invoice_query
      execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query:,
        variables: {id: invoice.id}
      )
    end

    it "returns the external id of the customer's default connection" do
      expect(execute_invoice_query.dig("data", "invoice")).to eq("taxProviderId" => "anrok-id")
    end

    context "when the invoice snapshotted the avalara connection" do
      let(:flagged_organization) { Organization.find(organization.id).tap { it.enable_feature_flag!(:multi_connection) } }

      before { create(:invoice_connection, invoice:, category: :tax, payment_provider_customer: nil, integration_customer: avalara_customer) }

      # The shared organization is frozen, and the resolver reads the flag through the current organization.
      def execute_invoice_query
        execute_graphql(
          current_user: membership.user,
          current_organization: flagged_organization,
          permissions: required_permission,
          query:,
          variables: {id: invoice.id}
        )
      end

      it "returns the external id of the invoice in the snapshotted connection" do
        expect(execute_invoice_query.dig("data", "invoice")).to eq("taxProviderId" => "avalara-id")
      end
    end
  end

  context "with a credit invoice" do
    let(:invoice) { create(:invoice, :credit, customer:, organization:) }
    let(:fee) do
      create(
        :credit_fee,
        invoice:,
        invoiceable: wallet_transaction,
        presentation_breakdowns: [build(:presentation_breakdown, organization:)]
      )
    end
    let(:wallet_transaction) { create(:wallet_transaction, organization:, wallet:) }
    let(:wallet) { create(:wallet, organization:, name: "wallet name") }

    before { fee }

    it "returns the invoice with the credit invoice" do
      result = execute_query(query:, variables: {id: invoice.id})

      data = result["data"]["invoice"]
      graphql_wallet_transaction = data.dig("fees", 0, "walletTransaction")
      expect(graphql_wallet_transaction["name"]).to eq("Custom Transaction Name")
      expect(graphql_wallet_transaction["walletName"]).to eq("wallet name")
      expect(data.dig("fees", 0, "presentationBreakdowns")).to eq([])
    end
  end

  context "with a credit purchase invoice" do
    let(:query) do
      <<~GQL
        query($id: ID!) {
          invoice(id: $id) {
            availableToCreditAmountCents
            creditableAmountCents
            offsettableAmountCents
            refundableAmountCents
            fees { creditableAmountCents offsettableAmountCents }
          }
        }
      GQL
    end

    let(:invoice) do
      create(:invoice, :credit_purchase, customer:, organization:, status: :finalized, payment_status: :succeeded, fees_amount_cents: 1000,
        sub_total_including_taxes_amount_cents: 1000, total_amount_cents: 1000, total_paid_amount_cents: 400)
    end
    let(:fee) { create(:credit_purchase_fee, invoice:, amount_cents: 1000, precise_amount_cents: 1000) }
    let(:charge_fee) { nil }
    let(:fixed_charge_fee) { nil }

    it "returns no amount to credit" do
      result = execute_query(query:, variables: {id: invoice.id})

      expect(result["data"]["invoice"]).to eq(
        "availableToCreditAmountCents" => "0",
        "creditableAmountCents" => "0",
        "offsettableAmountCents" => "0",
        "refundableAmountCents" => "0",
        "fees" => [{"creditableAmountCents" => "0", "offsettableAmountCents" => "0"}]
      )
    end
  end

  context "with payment_term" do
    let(:query) do
      <<~GQL
        query($id: ID!) {
          invoice(id: $id) {
            paymentTerm { termType days dayOfMonth monthOffset }
          }
        }
      GQL
    end

    it "returns the frozen term rather than the current customer term" do
      invoice.update!(payment_term: {term_type: "end_of_month"}, net_payment_term: nil)
      customer.update!(payment_term: {term_type: "net", days: 60}, net_payment_term: 60)

      response = execute_query(query:, variables: {id: invoice.id})

      expect(response["errors"]).to be_nil
      expect(response.dig("data", "invoice", "paymentTerm")).to eq(
        "termType" => "end_of_month", "days" => nil, "dayOfMonth" => nil, "monthOffset" => nil
      )
    end

    it "derives the term from the invoice alias for historical invoices" do
      invoice.update!(payment_term: nil, net_payment_term: 30)

      response = execute_query(query:, variables: {id: invoice.id})

      expect(response["errors"]).to be_nil
      expect(response.dig("data", "invoice", "paymentTerm")).to eq(
        "termType" => "net", "days" => 30, "dayOfMonth" => nil, "monthOffset" => nil
      )
    end
  end

  context "with integrations" do
    let(:query) do
      <<~GQL
        query($id: ID!) {
          invoice(id: $id) {
            externalHubspotIntegrationId
            externalSalesforceIntegrationId
            externalIntegrationId
          }
        }
      GQL
    end
    let(:hubspot_customer) { create(:hubspot_customer, customer:) }
    let(:salesforce_customer) { create(:salesforce_customer, customer:, is_default: false) }

    let(:link_ids) { [SecureRandom.uuid, SecureRandom.uuid].sort }
    let(:created_at) { Time.zone.now }
    let(:netsuite_customer) { create(:netsuite_customer, id: link_ids.last, customer:, created_at:) }
    let(:xero_customer) { create(:xero_customer, id: link_ids.first, customer:, is_default: false, created_at:) }

    before do
      create(:integration_resource, integration: hubspot_customer.integration, syncable: invoice, resource_type: :invoice, external_id: "hubspot-id")
      create(:integration_resource, integration: salesforce_customer.integration, syncable: invoice, resource_type: :invoice, external_id: "salesforce-id")

      create(:integration_resource, integration: netsuite_customer.integration, syncable: invoice, resource_type: :invoice, external_id: "netsuite-id")
      create(:integration_resource, integration: xero_customer.integration, syncable: invoice, resource_type: :invoice, external_id: "xero-id")
      create(:invoice_connection, invoice:, category: :accounting, payment_provider_customer: nil, integration_customer: netsuite_customer)
    end

    context "when multi_connection is disabled" do
      before do
        create(:invoice_connection, invoice:, category: "crm", integration_customer: hubspot_customer)
      end

      it "returns the external id of each customer's first connection" do
        response = execute_query(query:, variables: {id: invoice.id})

        expect(response.dig("data", "invoice")).to eq(
          "externalHubspotIntegrationId" => "hubspot-id",
          "externalSalesforceIntegrationId" => "salesforce-id",
          "externalIntegrationId" => "netsuite-id"
        )
      end
    end

    context "with multi_connection enabled" do
      let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }

      context "when the invoice snapshotted the hubspot connection" do
        before do
          create(:invoice_connection, invoice:, category: "crm", integration_customer: hubspot_customer)
        end

        it "returns only the hubspot external id" do
          response = execute_query(query:, variables: {id: invoice.id})

          expect(response.dig("data", "invoice")).to eq(
            "externalHubspotIntegrationId" => "hubspot-id",
            "externalSalesforceIntegrationId" => nil
          )
        end
      end

      context "when the invoice snapshotted the salesforce connection" do
        before do
          create(:invoice_connection, invoice:, category: "crm", integration_customer: salesforce_customer)
        end

        it "returns only the salesforce external id" do
          response = execute_query(query:, variables: {id: invoice.id})

          expect(response.dig("data", "invoice")).to eq(
            "externalHubspotIntegrationId" => nil,
            "externalSalesforceIntegrationId" => "salesforce-id"
          )
        end
      end

      context "when the invoice snapshotted the xero connection" do
        before { create(:invoice_connection, invoice:, category: :accounting, payment_provider_customer: nil, integration_customer: xero_customer) }

        it "returns the external id of the snapshotted connection" do
          response = execute_query(query:, variables: {id: invoice.id})

          expect(response.dig("data", "invoice")).to eq("externalIntegrationId" => "xero-id")
        end
      end
    end
  end

  context "with contract fees" do
    let(:query) do
      <<~GQL
        query($id: ID!) {
          invoice(id: $id) {
            productCatalogContracts {
              contract { id }
              productCatalogSections {
                productCategory { id }
                products {
                  product { id }
                  amountCents
                  feesCount
                  filters {
                    productFilter { id }
                    amountCents
                    feesCount
                  }
                }
              }
            }
          }
        }
      GQL
    end

    let(:contract) { create(:contract, customer:, name: "Platform") }
    let(:food) { create(:product_category, name: "Food") }
    let(:salad) { create(:product, product_category: food, name: "Salad") }
    let(:caesar) { create(:product_filter, product: salad, name: "Caesar") }
    let(:wine) { create(:product, product_category: nil, name: "Wine") }

    before do
      product_fee(salad, amount_cents: 1_000)
      product_fee(salad, amount_cents: 400, product_filter: caesar)
      product_fee(wine, amount_cents: 700)
    end

    def product_fee(product, amount_cents:, product_filter: nil)
      rate_card = create(:rate_card, product:, product_filter:)
      contract_rate_card = create(:contract_rate_card, contract:, rate_card:)

      create(:fee, invoice:, subscription: nil, fee_type: :product,
        invoiceable: product, contract:, contract_rate_card:, product_filter:, amount_cents:,
        rate_card_rate: create(:rate_card_rate, rate_card:))
    end

    it "groups the fees by contract, category, product and filter" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query:,
        variables: {id: invoice.id}
      )

      expect(result["data"]["invoice"]["productCatalogContracts"]).to eq([
        {
          "contract" => {"id" => contract.id},
          "productCatalogSections" => [
            {
              "productCategory" => {"id" => food.id},
              "products" => [
                {
                  "product" => {"id" => salad.id},
                  "amountCents" => "1400", # 1_000 unfiltered + 400 under the filter
                  "feesCount" => 2,
                  "filters" => [{"productFilter" => {"id" => caesar.id}, "amountCents" => "400", "feesCount" => 1}]
                }
              ]
            },
            {
              "productCategory" => nil,
              "products" => [{"product" => {"id" => wine.id}, "amountCents" => "700", "feesCount" => 1, "filters" => []}]
            }
          ]
        }
      ])
    end
  end
end
