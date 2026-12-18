# frozen_string_literal: true

class CreditNote < ApplicationRecord
  include PaperTrailTraceable
  include Sequenced
  include RansackUuidSearch
  include ExpiringDocumentUrl

  DB_PRECISION_SCALE = 5

  # NOTE: Status of the credit part
  # - available: a credit amount remain available
  # - consumed: the credit amount was totaly consumed
  CREDIT_STATUS = %i[available consumed voided].freeze

  # NOTE: Status of the refund part
  # - pending: the refund is pending for its execution
  # - refunded: the refund has been executed
  # - failed: the refund process has failed
  REFUND_STATUS = %i[pending succeeded failed].freeze

  TYPES = %w[credit refund offset].freeze

  REASON = %i[duplicated_charge product_unsatisfactory order_change order_cancellation fraudulent_charge other].freeze
  STATUS = %i[draft finalized deleted].freeze

  enum :credit_status, CREDIT_STATUS
  enum :refund_status, REFUND_STATUS, validate: {allow_nil: true}
  enum :reason, REASON, validate: true
  enum :status, STATUS

  expiring_document_urls :file, :xml_file

  monetize :credit_amount_cents
  monetize :balance_amount_cents
  monetize :refund_amount_cents
  monetize :offset_amount_cents
  monetize :total_amount_cents
  monetize :taxes_amount_cents,
    :coupons_adjustment_amount_cents,
    :wallet_adjustment_amount_cents,
    :sub_total_excluding_taxes_amount_cents,
    with_model_currency: :total_amount_currency

  sequenced scope: ->(credit_note) { CreditNote.where(invoice_id: credit_note.invoice_id) },
    lock_key: ->(credit_note) { credit_note.invoice_id }

  belongs_to :customer, -> { with_discarded }
  belongs_to :invoice
  belongs_to :organization

  has_one :billing_entity, through: :invoice

  has_one :metadata,
    class_name: "Metadata::ItemMetadata",
    as: :owner,
    dependent: :destroy

  has_many :items, class_name: "CreditNoteItem", dependent: :destroy
  has_many :fees, through: :items
  has_many :refunds
  has_many :invoice_settlements, foreign_key: :source_credit_note_id

  has_many :applied_taxes, class_name: "CreditNote::AppliedTax", dependent: :destroy
  has_many :taxes, through: :applied_taxes
  has_many :integration_resources, as: :syncable
  has_many :error_details, as: :owner, dependent: :destroy

  has_many :activity_logs,
    -> { order(logged_at: :desc) },
    class_name: "Clickhouse::ActivityLog",
    as: :resource

  has_one_attached :file
  has_one_attached :xml_file

  delegate :purchase_order_number, to: :invoice, allow_nil: true

  validates :total_amount_cents, numericality: {greater_than_or_equal_to: 0}
  validates :credit_amount_cents, numericality: {greater_than_or_equal_to: 0}
  validates :refund_amount_cents, numericality: {greater_than_or_equal_to: 0}
  validates :offset_amount_cents, numericality: {greater_than_or_equal_to: 0}
  validates :balance_amount_cents, numericality: {greater_than_or_equal_to: 0}

  before_save :ensure_number

  def self.ransackable_attributes(_auth_object = nil)
    %w[number id]
  end

  def self.ransackable_associations(_ = nil)
    %w[customer]
  end

  def currency
    total_amount_currency
  end

  def credited?
    credit_amount_cents.positive?
  end

  def refunded?
    refund_amount_cents.positive?
  end

  def has_offset?
    offset_amount_cents.positive?
  end

  # The QuickBooks documents a credit note becomes: a credit memo for its credit and offset, a refund receipt
  # for its refund. Shared by the QuickBooks sync and the check of whether a sync is still needed.
  def quickbooks_resource_types
    types = []
    types << "credit_note" if (credit_amount_cents + offset_amount_cents).positive?
    types << "refund_receipt" if refund_amount_cents.positive?
    types
  end

  def should_sync_credit_note?
    finalized? && customer.integration_customers.accounting_kind.any? { |c| c.integration.sync_credit_notes } &&
      !invoice.product_catalog?
  end

  def voidable?
    return false if voided?

    balance_amount_cents.positive?
  end

  def mark_as_voided!(timestamp: Time.current)
    update!(
      credit_status: :voided,
      voided_at: timestamp,
      balance_amount_cents: 0
    )
  end

  def before_tax_wallet?
    invoice.prepaid_credit_before_tax_amount_cents.positive?
  end

  # A normal API request can also target a voided invoice. Only the void service
  # splits its balance. Once issued, use the stored amounts for the document.
  attr_accessor :invoice_void

  def cumulative_rounding?
    return true if before_tax_wallet?
    return false if invoice.version_number < Invoice::COUPON_BEFORE_VAT_VERSION

    invoice_void || (issued_amounts? && invoice.voided?)
  end

  def prorate_whole_cents?
    before_tax_wallet? && !invoice.voided?
  end

  # Estimates and previews have no sequence yet. Issued notes keep their original position.
  def preceding_credit_notes
    if sequential_id
      invoice.credit_notes.where(sequential_id: ...sequential_id)
    else
      invoice.credit_notes
    end
  end

  def credits_remaining_amount?(estimate: false)
    return credits_remaining_taxable_fees? if cumulative_rounding?

    # During issuance the current items already count against the invoice.
    if estimate
      items.sum(&:precise_amount_cents) == invoice.fees.sum(&:creditable_amount_cents)
    else
      invoice.creditable_amount_cents.zero?
    end
  end

  def taxes_for_total_amount_cents
    cumulative_rounding? ? taxes_amount_cents : precise_taxes_amount_cents
  end

  def sub_total_including_taxes_amount_cents
    sub_total_excluding_taxes_amount_cents + taxes_for_total_amount_cents
  end

  def precise_wallet_adjustment_amount_cents
    return 0.to_d unless before_tax_wallet?

    ActiveRecord::Associations::Preloader.new(records: items.to_a, associations: :fee).call
    items.sum(&:precise_wallet_adjustment_amount_cents)
  end

  # Reconcile adjustments against the cents assigned to each line.
  def line_amount_cents(item)
    if cumulative_rounding?
      item.amount_cents
    else
      item.precise_amount_cents
    end
  end

  def total_adjustment_amount_cents
    items.sum { |item| line_amount_cents(item) }.round - sub_total_excluding_taxes_amount_cents
  end

  def credited_amounts_including_items
    amounts = previously_credited_amounts.dup
    column = credited_amount_column
    items.each { |item| amounts[item.fee_id] = amounts.fetch(item.fee_id, 0) + item[column] }
    amounts
  end

  def wallet_credit_amounts
    CreditNotes::WalletCreditAmounts.new(invoice.fees, previously_credited_amounts, credited_amounts_including_items, invoice_void:)
  end

  def wallet_adjustment_amount_cents
    if precise_wallet_adjustment_amount_cents.positive?
      total_adjustment_amount_cents - coupons_adjustment_amount_cents
    else
      0
    end
  end

  def precise_adjustment_amount_cents
    precise_coupons_adjustment_amount_cents + precise_wallet_adjustment_amount_cents
  end

  def sub_total_excluding_taxes_amount_cents
    unless cumulative_rounding?
      subtotal = items.sum(&:precise_amount_cents) - precise_coupons_adjustment_amount_cents
      # Repricing a contract draft can split an odd cent between notes before any wallet pays.
      return subtotal.round unless invoice.contract? && subtotal != subtotal.round
    end

    # During creation the note is already finalized when the total is adjusted for rounding.
    return total_amount_cents - taxes_amount_cents if issued_amounts?

    if before_tax_wallet? && invoice.coupons_amount_cents.positive?
      return wallet_credit_amounts.subtotal
    end

    # A void keeps fractional shares across all the fees in the request.
    credited_subtotal(credited_amounts_including_items).round - credited_subtotal(previously_credited_amounts).round
  end

  def precise_total
    items.sum(&:precise_amount_cents) - precise_adjustment_amount_cents + precise_taxes_amount_cents
  end

  def taxes_rounding_adjustment
    taxes_amount_cents - precise_taxes_amount_cents
  end

  def rounding_adjustment
    total_amount_cents - precise_total
  end

  def for_credit_invoice?
    invoice.credit?
  end

  private

  def issued_amounts?
    finalized? && total_amount_cents.positive? && !will_save_change_to_total_amount_cents?
  end

  # Estimates, previews and saved notes must count the current items exactly once.
  def credits_remaining_taxable_fees?
    amounts = credited_amounts_including_items

    invoice.fees.all? do |fee|
      next true unless fee.taxable?
      # An untaxed fee cannot absorb the last tax cent, but a fractional tax can round to zero.
      next true if fee.taxes_amount_cents.zero? && fee.taxes_precise_amount_cents.zero?

      # Fractions left across several fees can still carry a cent of tax.
      amounts.fetch(fee.id, 0) >= fee.amount_cents
    end
  end

  # A void carries fractions into its second note. Ordinary credits exhaust a fee
  # in whole cents, just like Fee#creditable_amount_cents.
  def credited_amount_column
    prorate_whole_cents? ? :amount_cents : :precise_amount_cents
  end

  def previously_credited_amounts
    return {} if sequential_id == 1

    @previously_credited_amounts ||= CreditNoteItem.where(organization_id:, credit_note_id: preceding_credit_notes.select(:id))
      .group(:fee_id).sum(credited_amount_column)
  end

  def credited_subtotal(amounts)
    if amounts.empty?
      0.to_d
    else
      invoice.fees.sum do |fee|
        next 0.to_d if fee.amount_cents.zero?

        fee.sub_total_excluding_taxes_amount_cents * amounts.fetch(fee.id, 0) / fee.amount_cents
      end
    end
  end

  def document_url_anchor_date
    issuing_date
  end

  def ensure_number
    return if number.present? && !status_changed_to_finalized?

    formatted_sequential_id = format("%03d", sequential_id)

    self.number = "#{invoice.number}-CN#{formatted_sequential_id}"
  end

  def status_changed_to_finalized?
    status_changed?(from: "draft", to: "finalized")
  end
end

# == Schema Information
#
# Table name: credit_notes
# Database name: primary
#
#  id                                      :uuid             not null, primary key
#  balance_amount_cents                    :bigint           default(0), not null
#  balance_amount_currency                 :string           default("0"), not null
#  coupons_adjustment_amount_cents         :bigint           default(0), not null
#  credit_amount_cents                     :bigint           default(0), not null
#  credit_amount_currency                  :string           not null
#  credit_status                           :integer
#  description                             :text
#  file                                    :string
#  issuing_date                            :date             not null
#  number                                  :string           not null
#  offset_amount_cents                     :bigint           default(0), not null
#  offset_amount_currency                  :string
#  precise_coupons_adjustment_amount_cents :decimal(30, 5)   default(0.0), not null
#  precise_taxes_amount_cents              :decimal(30, 5)   default(0.0), not null
#  reason                                  :integer          not null
#  refund_amount_cents                     :bigint           default(0), not null
#  refund_amount_currency                  :string
#  refund_status                           :integer
#  refunded_at                             :datetime
#  status                                  :integer          default("finalized"), not null
#  taxes_amount_cents                      :bigint           default(0), not null
#  taxes_rate                              :float            default(0.0), not null
#  total_amount_cents                      :bigint           default(0), not null
#  total_amount_currency                   :string           not null
#  voided_at                               :datetime
#  xml_file                                :string
#  created_at                              :datetime         not null
#  updated_at                              :datetime         not null
#  customer_id                             :uuid             not null
#  invoice_id                              :uuid             not null
#  organization_id                         :uuid             not null
#  sequential_id                           :integer          not null
#
# Indexes
#
#  index_credit_notes_on_customer_id                   (customer_id)
#  index_credit_notes_on_invoice_id                    (invoice_id)
#  index_credit_notes_on_invoice_id_and_sequential_id  (invoice_id,sequential_id) UNIQUE
#  index_credit_notes_on_organization_id               (organization_id)
#  index_finalized_credit_notes_by_cursor              (organization_id,created_at DESC,id DESC) WHERE (status = 1)
#
# Foreign Keys
#
#  fk_rails_...  (customer_id => customers.id)
#  fk_rails_...  (invoice_id => invoices.id)
#  fk_rails_...  (organization_id => organizations.id)
#
