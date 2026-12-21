# frozen_string_literal: true

# rubocop:disable Rails/Output,Rails/Exit
module TaskPrompt
  def self.ask(prompt)
    print prompt
    $stdin.gets.chomp
  end

  def self.confirm!(prompt)
    abort "Aborted." unless ask(prompt).downcase == "y"
  end

  def self.confirm?(prompt)
    ask(prompt).downcase == "y"
  end

  def self.ask_for_organization
    organization_id = ask("Organization ID: ")
    organization = Organization.find_by(id: organization_id)
    abort "Organization not found with ID: #{organization_id}" unless organization

    puts "Organization found: #{organization.name} (#{organization.id})"
    confirm!("Is this the correct organization? (y/n): ")

    organization
  end

  def self.ask_for_ids(prompt)
    ask(prompt).split(/[\s,]+/).reject(&:empty?)
  end

  # nil when the answer is `none` alone
  def self.ask_for_ids_or_none(prompt)
    ids = ask_for_ids(prompt)
    if ids.size == 1 && ids.first.casecmp?("none")
      nil
    else
      ids
    end
  end

  # Asks the subscription, then the contract IDs. Each comes back nil when skipped (`none`, or left blank while the
  # other prompt lists IDs), empty for the whole scope (blank), or as the listed IDs.
  def self.ask_for_owner_ids(verb:, blank_hint:)
    subscription_ids = ask_for_ids_or_none(
      "Subscription IDs to #{verb} (comma or space separated; blank #{blank_hint} unless contract IDs are listed next; " \
      "none skips subscriptions): "
    )
    contract_ids = ask_for_ids_or_none(
      "Contract IDs to #{verb} (comma or space separated; blank #{blank_hint} unless subscription IDs were listed; " \
      "none skips contracts): "
    )
    listed = subscription_ids&.any? || contract_ids&.any?
    subscription_ids = nil if listed && subscription_ids&.empty?
    contract_ids = nil if listed && contract_ids&.empty?

    [subscription_ids, contract_ids]
  end

  def self.ask_for_subscription_ids
    ask_for_ids("Subscription IDs to refill (comma or space separated, leave blank to fill a whole organization): ")
  end

  # The listed subscriptions of the organization, or a random sample of its active ones within `scope`.
  # `subscription_ids` are the answer of an ID prompt the caller already asked.
  def self.ask_for_sampled_subscriptions(organization, scope: nil, scope_label: "match the scope", subscription_ids: nil)
    subscription_ids ||= ask_for_subscription_ids
    if subscription_ids.any?
      subscriptions = Subscription.where(organization_id: organization.id, id: subscription_ids).to_a
      missing_ids = subscription_ids - subscriptions.map(&:id)
      puts "Not found in the organization, skipped: #{missing_ids.join(", ")}" if missing_ids.any?

      return subscriptions
    end

    active_subscriptions = Subscription.active.where(organization_id: organization.id)
    puts "Organization has #{active_subscriptions.count} active subscription(s)."

    eligible_subscriptions = active_subscriptions
    if scope
      eligible_subscriptions = active_subscriptions.merge(scope)
      eligible_count = eligible_subscriptions.count
      puts "#{eligible_count} of them #{scope_label}, sampled among those."
      return [] if eligible_count.zero?
    end

    sample_size = ask_for_sample_size("Number of active subscriptions to sample [50]: ")

    eligible_subscriptions
      .order(Arel.sql("RANDOM()"))
      .limit(sample_size)
      .to_a
  end

  # Contracts are asked only when `contracts` holds some, so organizations without them keep the subscription
  # prompts alone. Both ID prompts come first (see ask_for_owner_ids), then the sample sizes of the blank ones.
  def self.ask_for_sampled_subscriptions_and_contracts(organization, verb:, subscription_scope:, subscription_scope_label:,
    contracts:, contracts_label:)
    subscription_ids, contract_ids = if contracts.exists?
      ask_for_owner_ids(verb:, blank_hint: "samples the organization")
    else
      [ask_for_ids("Subscription IDs to #{verb} (comma or space separated, leave blank to sample the organization): "), nil]
    end

    sampled_subscriptions = if subscription_ids.nil?
      []
    else
      ask_for_sampled_subscriptions(organization, scope: subscription_scope, scope_label: subscription_scope_label, subscription_ids:)
    end
    sampled_contracts = contract_ids.nil? ? [] : ask_for_sampled_contracts(contracts, contract_ids:, label: contracts_label)

    [sampled_subscriptions, sampled_contracts]
  end

  # The listed contracts among `contracts`, or a random sample of them. `label` names them in the output.
  def self.ask_for_sampled_contracts(contracts, contract_ids:, label:)
    if contract_ids.any?
      listed = contracts.where(id: contract_ids).to_a
      missing_ids = contract_ids - listed.map(&:id)
      puts "Not found among the organization's #{label}, skipped: #{missing_ids.join(", ")}" if missing_ids.any?

      return listed
    end

    puts "Organization has #{contracts.count} #{label}."
    sample_size = ask_for_sample_size("Number of contracts to sample [50]: ")

    contracts.order(Arel.sql("RANDOM()")).limit(sample_size).to_a
  end

  def self.ask_for_sample_size(prompt)
    input = ask(prompt)
    sample_size = input.empty? ? 50 : Integer(input, exception: false)
    abort "Invalid sample size: expected a positive integer." unless sample_size&.positive?

    sample_size
  end

  def self.ask_for_timestamp_range
    from_time = ask_for_timestamp("From timestamp (UTC, e.g. 2026-01-01 00:00:00): ")
    to_time = ask_for_timestamp("To timestamp (UTC, e.g. 2026-01-31 23:59:59): ")

    abort "from_timestamp must be before to_timestamp" if from_time > to_time

    [from_time, to_time]
  end

  def self.ask_for_timestamp(prompt)
    input = ask(prompt)
    timestamp = Time.zone.parse(input)
    abort "Invalid timestamp: #{input}" unless timestamp

    timestamp
  end

  def self.ask_for_date(prompt, default:)
    input = ask("#{prompt} [#{default}]: ")
    return default if input.empty?

    date = begin
      Date.parse(input)
    rescue ArgumentError
      nil
    end
    abort "Invalid date: #{input}" unless date

    date
  end
end
# rubocop:enable Rails/Output,Rails/Exit
