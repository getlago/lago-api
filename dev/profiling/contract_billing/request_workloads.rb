# frozen_string_literal: true

# Run with `bin/rails runner dev/profiling/contract_billing/request_workloads.rb`
# under both revisions. Fixtures, correctness checks, and Rails boot are outside capture.
require "fileutils"
require "json"
require "vernier"

GROUPS = 30
VERSIONS_PER_GROUP = 365
SELECTION_REPEATS = 50
FEE_COUNT = GROUPS * VERSIONS_PER_GROUP
TAX_CENTS = 17
TIMESTAMP = Time.utc(2027, 12, 31)

ProductKey = Data.define(:product_id, :product_filter_id)
CardVersion = Data.define(:contract_id, :rate_card, :effective_date, :created_at, :id)

def selection_workload
  service = ContractRateCards::SelectEffectiveService
  first_day = Date.new(2027, 1, 1)
  groups = Array.new(GROUPS) do |group|
    product = ProductKey.new(product_id: group, product_filter_id: nil)
    Array.new(VERSIONS_PER_GROUP) do |offset|
      CardVersion.new(contract_id: "synthetic-contract", rate_card: product, effective_date: first_day + offset,
        created_at: TIMESTAMP, id: group * VERSIONS_PER_GROUP + offset)
    end
  end
  shuffled = groups.flatten.shuffle(random: Random.new(441))
  expected_ids = shuffled.map { it.rate_card.product_id }.uniq.map { |group| groups.fetch(group).last.id }
  date = TIMESTAMP.to_date
  selected = nil
  action = lambda do
    SELECTION_REPEATS.times do
      selected = service.call!(contract_rate_cards: shuffled, date:).contract_rate_cards
    end
  end
  verify = lambda do
    raise "unexpected effective card versions" unless selected.map(&:id) == expected_ids

    {selected_cards_per_call: selected.size}
  end
  [action, verify]
end

def tax_workload
  Fees.const_get(:ApplyProviderTaxesService)
  organization = Organization.new(default_currency: "EUR")
  billing_entity = BillingEntity.new(organization:)
  customer = Customer.new(organization:, billing_entity:, currency: "EUR", timezone: "UTC")
  contract = Contract.new(organization:, customer:, billing_entity:)
  service = Contracts::CurrentUsageService.new(contract:, timestamp: TIMESTAMP)

  fees = Array.new(FEE_COUNT) do
    Fee.new(amount_cents: 200, amount_currency: "EUR", precise_coupons_amount_cents: 0)
  end
  raise "fixture fees must be unsaved and taxable" unless fees.all? { |fee| !fee.persisted? && fee.taxable? }

  tax_result = Integrations::Aggregator::Taxes::TaxResult
  tax = tax_result::TaxBreakdownItem.new(name: "Synthetic tax", rate: "0.085", tax_amount: TAX_CENTS, type: "tax")
  provider_rows = fees.reverse_each.map do |fee|
    tax_result.new(item_key: fee.item_key, item_id: nil, item_code: "synthetic-tax-line",
      amount_cents: fee.amount_cents, tax_amount_cents: TAX_CENTS, tax_breakdown: [tax])
  end

  provider = Integrations::Aggregator::Taxes::Invoices::CreateDraftService
  response = provider::Result.new
  response.fees = provider_rows
  requests = 0
  tax_application = nil
  action = lambda do
    original = provider.method(:call)
    provider.define_singleton_method(:call) do |invoice:, fees:|
      raise "unexpected request batch" unless invoice.is_a?(Invoice) && fees.size == FEE_COUNT

      requests += 1
      response
    end
    begin
      # Isolate matching and real fee-tax application from pricing and the provider.
      tax_application = service.send(:apply_provider_taxes, fees)
    ensure
      provider.define_singleton_method(:call, original)
    end
  end
  verify = lambda do
    raise "expected one provider request" unless tax_application.success? && requests == 1
    raise "unexpected per-fee taxes" unless fees.all? { it.taxes_amount_cents == TAX_CENTS && it.applied_taxes.size == 1 }

    total = fees.sum(&:taxes_amount_cents)
    raise "unexpected total taxes" unless total == TAX_CENTS * FEE_COUNT

    {provider_requests: requests, taxes_amount_cents: total}
  end
  [action, verify]
end

def run_workload(workload, mode:, output:)
  action, verify = (workload == "selection") ? selection_workload : tax_workload
  FileUtils.mkdir_p(File.dirname(output)) if mode == "profile"
  GC.start
  gc_before = GC.stat
  started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  profile = if mode == "profile"
    Vernier.profile(interval: 1_000, allocation_interval: 0) { action.call }
  else
    action.call
    nil
  end
  elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at
  gc_after = GC.stat
  profile&.write(out: output)

  dimensions = if workload == "selection"
    {workload: "synthetic_card_version_selection", groups: GROUPS, versions_per_group: VERSIONS_PER_GROUP, calls: SELECTION_REPEATS}
  else
    {workload: "synthetic_current_usage_tax_matching_and_application", fees: FEE_COUNT, reverse_provider_rows: FEE_COUNT, calls: 1}
  end
  gc_delta = %i[total_allocated_objects minor_gc_count major_gc_count].index_with { |name| gc_after.fetch(name) - gc_before.fetch(name) }
  puts JSON.generate(dimensions.merge(verify.call, mode:, elapsed_seconds: elapsed, gc_delta:, profile: (output if mode == "profile")))
end

mode = ENV.fetch("RUN_MODE", "profile")
raise "RUN_MODE must be profile or measure" unless %w[profile measure].include?(mode)

output = ENV.fetch("PROFILE_OUTPUT")
workload = ENV.fetch("WORKLOAD", "all")
case workload
when "selection", "taxes"
  run_workload(workload, mode:, output:)
when "all"
  %w[selection taxes].each do |name|
    run_workload(name, mode:, output: "#{output.delete_suffix(".json")}.#{name}.json")
  end
else
  raise "WORKLOAD must be selection, taxes, or all"
end
