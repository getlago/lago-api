# frozen_string_literal: true

module Auth
  # Counts authentication attempts in fixed time windows, in a store shared by all API processes, to slow down
  # credential stuffing, password guessing, password reset abuse and self-serve signup abuse on the public auth
  # mutations. Identifiers (client IP or network, email, or both for a rule keyed on the pair) are hashed before
  # being used in cache keys.
  # When Redis is unavailable, attempts are not counted and nothing is blocked.
  # retry_after reads the window end recorded on the first hit, since the store cannot read a key's TTL. Only rules
  # declared with retry_after: true record it, so the others keep one round trip per hit.
  module AttemptsThrottle
    Rule = Data.define(:limit, :period, :identifier, :retry_after) do
      def initialize(limit:, period:, identifier:, retry_after: false)
        super
      end
    end

    RULES = {
      login_per_ip: Rule.new(limit: 30, period: 1.minute, identifier: :ip),
      # Self-serve: per IPv4 address or IPv6 /64, then per /48, so rotating IPv6 addresses does not reset the count.
      login_per_ip_network: Rule.new(limit: 30, period: 1.minute, identifier: :ip_network),
      # 20 networks at their own limit: a few neighbours on a carrier or cloud /48 cannot lock out the others.
      login_per_ip_block: Rule.new(limit: 600, period: 1.minute, identifier: :ip_block),
      # Keyed on the pair, so that requests from other IPs cannot lock a user out of password login.
      login_per_email_and_ip: Rule.new(limit: 10, period: 15.minutes, identifier: %i[email ip]),
      # Password guessing spread over many IPs.
      login_per_email: Rule.new(limit: 100, period: 15.minutes, identifier: :email),
      password_reset_per_ip: Rule.new(limit: 10, period: 1.hour, identifier: :ip_network),
      password_reset_per_email: Rule.new(limit: 3, period: 1.hour, identifier: :email),
      # Dedicated captcha budget for the password reset, separate from signup's, so a reset scanner firing junk
      # tokens cannot exhaust the signup captcha budget and block real signups from the same network.
      password_reset_captcha_per_ip: Rule.new(limit: 60, period: 10.minutes, identifier: :ip_network),
      password_reset_captcha_per_ip_block: Rule.new(limit: 300, period: 10.minutes, identifier: :ip_block),
      credentials_per_ip: Rule.new(limit: 20, period: 10.minutes, identifier: :ip),
      # Self-serve signup, reached only through GuardsSignupAttempts::GUARDS. Counted for each token that will reach
      # Google, to bound those calls; junk tokens from one address can use it up for the rest of its window:
      signup_captcha_per_ip: Rule.new(limit: 60, period: 10.minutes, identifier: :ip_network),
      signup_captcha_per_ip_block: Rule.new(limit: 300, period: 10.minutes, identifier: :ip_block),
      # Counted once reCAPTCHA passes, so tokens Google refuses never use these up:
      signup_per_ip: Rule.new(limit: 10, period: 1.hour, identifier: :ip_network),
      signup_per_ip_daily: Rule.new(limit: 30, period: 1.day, identifier: :ip_network),
      signup_per_ip_block: Rule.new(limit: 50, period: 1.hour, identifier: :ip_block),
      signup_resend_per_ip: Rule.new(limit: 10, period: 1.hour, identifier: :ip_network),
      signup_resend_per_ip_block: Rule.new(limit: 50, period: 1.hour, identifier: :ip_block),
      signup_confirm_per_ip: Rule.new(limit: 20, period: 10.minutes, identifier: :ip_network),
      signup_confirm_password_per_ip: Rule.new(limit: 10, period: 10.minutes, identifier: :ip_network),
      # Lookups by a link token, a signup secret or an email, before any other work:
      signup_verification_per_ip: Rule.new(limit: 30, period: 10.minutes, identifier: :ip_network),
      signup_status_per_ip: Rule.new(limit: 60, period: 1.minute, identifier: :ip_network),
      signup_exchange_per_ip: Rule.new(limit: 20, period: 10.minutes, identifier: :ip_network),
      signup_email_check_per_ip: Rule.new(limit: 60, period: 1.minute, identifier: :ip_network),
      signup_lookup_per_ip_block: Rule.new(limit: 300, period: 1.minute, identifier: :ip_block),
      # Every signup email to one mailbox, whatever sent it. Callers pass Signups::ValidateEmailService.mailbox_key,
      # so addresses that differ only by a +tag share a counter.
      signup_email_per_minute: Rule.new(limit: 1, period: 1.minute, identifier: :email),
      signup_email_per_hour: Rule.new(limit: 3, period: 1.hour, identifier: :email),
      agent_challenge_per_ip: Rule.new(limit: 60, period: 1.minute, identifier: :ip),
      agent_challenge_per_key: Rule.new(limit: 10, period: 1.minute, identifier: %i[public_key ip]),
      agent_proof_per_ip: Rule.new(limit: 60, period: 1.minute, identifier: :ip),
      # Each change is a Lago plan change on the merchant's organization: a subscription, a termination invoice
      # and webhooks. Enrolling again in the same plan is free and not counted.
      agent_plan_change_per_registration: Rule.new(limit: 3, period: 1.hour, identifier: :registration),
      # The claim page, a browser flow without a token. Keyed on the claim code the owner typed, to bound the mails one
      # code can trigger and the guesses at its six-digit verification code, and on the mailbox, as the signup mails are.
      agent_claim_per_ip: Rule.new(limit: 60, period: 1.minute, identifier: :ip_network),
      agent_claim_mail_per_code: Rule.new(limit: 3, period: 10.minutes, identifier: :code),
      agent_claim_mail_per_email: Rule.new(limit: 3, period: 1.hour, identifier: :email),
      agent_claim_verify_per_code: Rule.new(limit: 5, period: 10.minutes, identifier: :code),
      # Every authenticated SCIM request, keyed on the token id (never the secret).
      scim_requests_per_token: Rule.new(limit: 600, period: 1.minute, identifier: :scim_token, retry_after: true),
      # Failed SCIM authentications only; a token with the right secret is never refused by these counters. Identity
      # providers share egress IPs between their tenants, so a wrong secret on a known token id is counted per
      # (network, token id) and a dead token only blocks itself from that network. It has no bound across networks:
      # the 256-bit secret is what stops guessing.
      scim_failed_auth_per_token: Rule.new(
        limit: 30, period: 10.minutes, identifier: %i[ip_network scim_token], retry_after: true
      ),
      # A malformed or missing token, or an unknown token id, is counted per network, then per block, so random ids
      # or rotating IPv6 /64s within a /48 cannot get past the bound. 10 networks at their own limit fill a block.
      scim_failed_auth_per_ip: Rule.new(limit: 30, period: 10.minutes, identifier: :ip_network, retry_after: true),
      scim_failed_auth_per_ip_block: Rule.new(limit: 300, period: 10.minutes, identifier: :ip_block, retry_after: true)
    }.freeze

    # Built on first use only, and once per process.
    DEFAULT_STORE = Concurrent::Delay.new do
      ActiveSupport::Cache::RedisCacheStore.new(**Lago::RedisConfigBuilder.new.throttling)
    end

    # Counters must be shared by every API process, so they live in the throttling Redis by default.
    # Only specs set another store, so the shared module state is safe across threads.
    class << self
      attr_writer :store # rubocop:disable ThreadSafety/ClassAndModuleAttributes

      def store
        @store || DEFAULT_STORE.value # rubocop:disable ThreadSafety/ClassInstanceVariable
      end
    end

    module_function

    # Records an attempt and returns true when it goes over the limit.
    def hit!(rule_name, *identifiers)
      return false if identifiers.any?(&:blank?)

      rule = RULES.fetch(rule_name)
      key = cache_key(rule_name, *identifiers)
      count = store.increment(key, 1, expires_in: rule.period)
      if rule.retry_after && count.to_i == 1
        store.write(reset_key(key), (Time.current + rule.period).to_f, expires_in: rule.period)
      end

      count.to_i > rule.limit
    end

    # Seconds until the window of the rule resets, rounded up and at least 1, so a client that waits that long is not
    # refused once more. The rule period when no window end is recorded (a blank identifier, no hit yet, or a store
    # error), and never more: the window end comes from the clock of another process.
    def retry_after(rule_name, *identifiers)
      rule = RULES.fetch(rule_name)
      raise ArgumentError, "#{rule_name} does not record its window end" unless rule.retry_after

      period = rule.period.to_i
      return period if identifiers.any?(&:blank?)

      reset_at = store.read(reset_key(cache_key(rule_name, *identifiers)))
      if reset_at.nil?
        period
      else
        (reset_at.to_f - Time.current.to_f).ceil.clamp(1, period)
      end
    end

    # True when one more attempt would go over the limit, without recording one.
    def at_limit?(rule_name, *identifiers)
      return false if identifiers.any?(&:blank?)

      store.read(cache_key(rule_name, *identifiers), raw: true).to_i >= RULES.fetch(rule_name).limit
    end

    # True the first time per name in each period, so an alert that would repeat on every request is reported once. A
    # store error also answers true: only an earlier report in the period silences it.
    def first_in_period?(name, period)
      store.write("auth_attempts:once:#{name}", true, unless_exist: true, expires_in: period) != false
    end

    def reset!(rule_name, *identifiers)
      return if identifiers.any?(&:blank?)

      key = cache_key(rule_name, *identifiers)
      store.delete_multi([key, reset_key(key)])
    end

    def cache_key(rule_name, *identifiers)
      rule = RULES.fetch(rule_name)
      types = Array(rule.identifier)
      raise ArgumentError, "#{rule_name} expects #{types.join(", ")}" if types.size != identifiers.size

      value = types.zip(identifiers).map { |type, identifier| normalize(type, identifier) }.join("|")
      "auth_attempts:#{rule_name}:#{Digest::SHA256.hexdigest(value)}"
    end

    def reset_key(key)
      "#{key}:reset_at"
    end

    # Emails go through the normalization of the User lookup (invisible characters removed, dash lookalikes replaced,
    # case and Unicode spelling ignored), so spelling variants of one address share a counter.
    def normalize(type, identifier)
      case type
      when :email then User.email_lookup_key(identifier)
      when :public_key then identifier.to_s.strip
      when :ip_network then ip_prefix(identifier, ipv6_prefix: 64)
      when :ip_block then ip_prefix(identifier, ipv6_prefix: 48)
      # :scim_token lands here on purpose: token ids are UUIDs, which PostgreSQL matches in any case, so both casings
      # of one id share a counter.
      else identifier.to_s.strip.downcase
      end
    end

    # IPv4 per address: a /24 is shared by unrelated companies behind cloud egress. IPv6 per prefix: a client
    # usually holds a whole /64, and tunnel brokers hand out free /48s.
    def ip_prefix(identifier, ipv6_prefix:)
      ip = IPAddr.new(identifier.to_s.strip).native
      ip.ipv6? ? "#{ip.mask(ipv6_prefix)}/#{ipv6_prefix}" : ip.to_s
    rescue IPAddr::Error
      identifier.to_s.strip.downcase
    end
  end
end
