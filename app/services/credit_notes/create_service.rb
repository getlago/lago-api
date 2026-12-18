# frozen_string_literal: true

module CreditNotes
  class CreateService < BaseService
    Result = BaseResult[:credit_note]

    def initialize(invoice:, allocated_taxes: nil, **args)
      @invoice = invoice
      @allocated_taxes = allocated_taxes
      args = args.with_indifferent_access
      @items_attr = args[:items]
      @reason = args[:reason] || :other
      @description = args[:description]
      @credit_amount_cents = args[:credit_amount_cents] || 0
      @refund_amount_cents = args[:refund_amount_cents] || 0
      @offset_amount_cents = args[:offset_amount_cents] || 0
      @metadata_value = args[:metadata]

      @automatic = args.key?(:automatic) ? args[:automatic] : false
      @context = args[:context]

      super
    end

    def call
      return result.not_found_failure!(resource: "invoice") unless invoice
      return result.forbidden_failure! unless should_create_credit_note?
      return result.forbidden_failure! if product_fee_feature_unavailable?
      return result.not_allowed_failure!(code: "invalid_type_or_status") unless valid_type_or_status?

      ActiveRecord::Base.transaction do
        result.credit_note = CreditNote.new(
          organization_id: invoice.organization_id,
          customer: invoice.customer,
          invoice:,
          issuing_date:,
          total_amount_currency: invoice.currency,
          credit_amount_currency: invoice.currency,
          refund_amount_currency: invoice.currency,
          offset_amount_currency: invoice.currency,
          balance_amount_currency: invoice.currency,
          credit_amount_cents:,
          refund_amount_cents:,
          offset_amount_cents:,
          reason:,
          description:,
          credit_status: "available",
          status: credit_note_status
        )

        if metadata_value
          credit_note.build_metadata(
            organization_id: credit_note.organization_id,
            value: metadata_value
          )
          credit_note.metadata.save! if context != :preview
        end

        credit_note.save! if context != :preview

        create_items
        result.raise_if_error!

        compute_amounts_and_taxes
        result.raise_if_error!

        valid_credit_note?
        result.raise_if_error!

        credit_note.credit_status = "available" if credit_note.credited?
        credit_note.refund_status = "pending" if credit_note.refunded?

        credit_note.assign_attributes(
          total_amount_cents: credit_note.credit_amount_cents +
            credit_note.refund_amount_cents +
            credit_note.offset_amount_cents,
          balance_amount_cents: credit_note.credit_amount_cents
        )
        reconcile_allocated_amounts if allocated_taxes
        CreditNotes::AdjustAmountsWithRoundingService.call!(credit_note:)

        next if context == :preview

        credit_note.save!

        if offset_amount_cents.positive?
          InvoiceSettlements::CreateService.call!(
            invoice: invoice,
            source_credit_note: credit_note,
            amount_cents: offset_amount_cents,
            amount_currency: invoice.currency
          )
        end

        void_prepaid_credit if void_prepaid_credit?
      end
      return result if context == :preview

      if credit_note.finalized?
        after_commit do
          track_credit_note_created
          deliver_webhook
          Utils::ActivityLog.produce(credit_note, "credit_note.created")
          CreditNotes::GenerateDocumentsJob.perform_later(credit_note)
          deliver_email
          handle_refund if should_handle_refund?
          report_to_tax_provider

          if credit_note.should_sync_credit_note?
            Integrations::Aggregator::CreditNotes::CreateJob.perform_later(credit_note:)
          end
        end
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseService::FailedResult => e
      e.result
    end

    private

    attr_accessor :invoice,
      :allocated_taxes,
      :items_attr,
      :reason,
      :description,
      :credit_amount_cents,
      :refund_amount_cents,
      :offset_amount_cents,
      :metadata_value,
      :automatic,
      :context

    delegate :credit_note, to: :result
    delegate :customer, to: :invoice

    def invalid_reason?
      CreditNote.reasons.keys.exclude?(reason.to_s)
    end

    def should_create_credit_note?
      # NOTE: created from subscription termination
      return true if automatic

      # NOTE: credit note is a premium feature
      License.premium?
    end

    def product_fee_feature_unavailable?
      return false if invoice.organization.feature_flag_enabled?(:product_catalog)
      return false unless items_attr.is_a?(Array)

      fee_ids = items_attr.filter_map { |item| item[:fee_id] if item.respond_to?(:key?) && item.key?(:fee_id) }
      invoice.fees.where(id: fee_ids).product.exists?
    end

    def valid_type_or_status?
      return true if automatic
      return false if invoice.credit_purchase?
      return false if invoice.status.in?(%w[pending failed])

      if invoice.credit?
        return false if prepaid_credit_wallet.nil?

        if invoice.payment_pending? || invoice.payment_failed?
          return false if non_offset_amounts_present?
        else
          return false unless invoice.payment_succeeded?
        end
      end

      invoice.version_number >= Invoice::CREDIT_NOTES_MIN_VERSION
    end

    def non_offset_amounts_present?
      credit_amount_cents.positive? || refund_amount_cents.positive?
    end

    # NOTE: credit notes only support draft/finalized; voided invoices map to
    #       finalized, and previews are never persisted so finalized is safe.
    def credit_note_status
      return "finalized" if invoice.voided?
      return "finalized" if context == :preview

      invoice.status
    end

    # NOTE: issuing_date must be in customer time zone (accounting date)
    def issuing_date
      Time.current.in_time_zone(customer.applicable_timezone).to_date
    end

    def create_items
      return result.validation_failure!(errors: {items: ["must_be_an_array"]}) unless items_attr.is_a?(Array)

      amounts = items_attr.map { |item| parse_item_amount_cents(item[:amount_cents]) }
      return result.single_validation_failure!(field: :amount_cents, error_code: "invalid_value") if amounts.any?(&:nil?)

      # Fractional items can round to zero individually while consuming a cent together.
      booked = if allocated_taxes
        items_attr.pluck(:allocated_amount_cents)
      elsif amounts.all? { |amount| amount.round.zero? && !amount.negative? } && amounts.sum.round.positive?
        Integrations::Aggregator::Taxes::Allocation.call(amounts.sum, amounts)
      else
        amounts.map(&:round)
      end

      items_attr.each_with_index do |item_attr, index|
        item = credit_note.items.new(
          organization_id: invoice.organization_id,
          fee: invoice.fees.find_by(id: item_attr[:fee_id]),
          amount_cents: booked[index],
          precise_amount_cents: amounts[index],
          amount_currency: invoice.currency
        )
        break unless valid_item?(item)

        item.save! unless context == :preview
      end
    end

    # Rounding both halves of a split independently can book the same cent twice.
    def reconcile_allocated_amounts
      subtotal = credit_note.sub_total_excluding_taxes_amount_cents
      if credit_note.precise_coupons_adjustment_amount_cents.positive?
        credit_note.coupons_adjustment_amount_cents = credit_note.items.sum(&:amount_cents) - subtotal
      end

      credit_note.taxes_amount_cents = allocated_taxes.values.sum
      credit_note.applied_taxes.each do |row|
        amount = allocated_taxes.fetch([row.tax_code, row.tax_rate])
        row.update!(amount_cents: amount) if row.amount_cents != amount
      end
    end

    def parse_item_amount_cents(value)
      return BigDecimal(0) if value.nil?
      return unless value.is_a?(Numeric) || value.is_a?(String)

      amount_cents = BigDecimal(value.to_s)
      amount_cents if amount_cents.finite?
    rescue ArgumentError
      nil
    end

    def valid_item?(item)
      CreditNotes::ValidateItemService.new(result, item:).valid?
    end

    def valid_credit_note?
      CreditNotes::ValidateService.new(result, item: credit_note).valid?
    end

    def track_credit_note_created
      types = if credit_note.credited? && credit_note.refunded?
        "both"
      elsif credit_note.credited?
        "credit"
      elsif credit_note.refunded?
        "refund"
      end

      SegmentTrackJob.perform_later(
        membership_id: CurrentContext.membership,
        event: "credit_note_issued",
        properties: {
          organization_id: credit_note.organization.id,
          credit_note_id: credit_note.id,
          invoice_id: credit_note.invoice_id,
          credit_note_method: types
        }
      )
    end

    def deliver_webhook
      SendWebhookJob.perform_later(
        "credit_note.created",
        credit_note
      )
    end

    def deliver_email
      # NOTE: We already check the premium state for the credit note creation
      return unless credit_note.billing_entity.email_settings.include?("credit_note.created")

      CreditNoteMailer.with(credit_note:)
        .created.deliver_later(wait: 3.seconds)
    end

    def should_handle_refund?
      return false unless credit_note.refunded?
      return false unless credit_note.invoice.payment_succeeded?

      invoice_payment.present?
    end

    def invoice_payment
      @invoice_payment ||= credit_note.invoice.refundable_payment
    end

    def handle_refund
      case invoice_payment.payment_provider
      when PaymentProviders::StripeProvider
        CreditNotes::Refunds::StripeCreateJob.perform_later(credit_note)
      when PaymentProviders::GocardlessProvider
        CreditNotes::Refunds::GocardlessCreateJob.perform_later(credit_note)
      when PaymentProviders::AdyenProvider
        CreditNotes::Refunds::AdyenCreateJob.perform_later(credit_note)
      end
    end

    def report_to_tax_provider
      CreditNotes::ProviderTaxes::ReportJob.perform_later(credit_note:)
    end

    def compute_amounts_and_taxes
      taxes_result = CreditNotes::ComputeTaxesService.call(credit_note:, adjust_rounding: credit_note_for_all_remaining_amount?)
      result.fail_with_error!(taxes_result.error) unless taxes_result.success?
    end

    def credit_note_for_all_remaining_amount?
      return false unless invoice.creditable_amount_cents.zero?
      return true unless allocated_taxes

      invoice.credit_notes.sum(:total_amount_cents) + credit_amount_cents + refund_amount_cents >= invoice.sub_total_including_taxes_amount_cents
    end

    def prepaid_credit_wallet
      @prepaid_credit_wallet ||= invoice.associated_active_wallet
    end

    def void_prepaid_credit
      wallet_credit = WalletCredit.from_amount_cents(wallet: prepaid_credit_wallet, amount_cents: credit_note.refund_amount_cents)
      # When the wallet is traceable, we want to specify which wallet transaction to void. Otherwise, the void service
      # will void inbound transactions (decrease remaining amount) based on their priority.
      wallet_transaction = prepaid_credit_wallet.traceable? ? invoice.prepaid_credit_fee.invoiceable : nil
      WalletTransactions::VoidService.call!(
        wallet: prepaid_credit_wallet,
        wallet_credit: wallet_credit,
        inbound_wallet_transaction: wallet_transaction,
        credit_note_id: credit_note.id
      )
    end

    def void_prepaid_credit?
      invoice.credit? && prepaid_credit_wallet.present?
    end
  end
end
