# frozen_string_literal: true

require "rails_helper"

RSpec.describe Auth::AttemptsThrottle do
  let(:cache) { ActiveSupport::Cache::MemoryStore.new }

  before { described_class.store = cache }

  describe ".hit!" do
    it "returns true once the limit is exceeded" do
      results = Array.new(4) { described_class.hit!(:password_reset_per_email, "user@example.com") }

      expect(results).to eq([false, false, false, true])
    end

    it "counts identifiers case-insensitively" do
      3.times { described_class.hit!(:password_reset_per_email, "User@Example.com ") }

      expect(described_class.hit!(:password_reset_per_email, "user@example.com")).to be(true)
    end

    it "counts email spelling variants that resolve to the same user together" do
      variants = ["jane\u2013doe@example.com", "jane-d\u200Boe@example.com", "\uFEFFjane\u2212doe@example.com"]

      expect(variants.map { User.normalize_value_for(:email, it) }.uniq).to eq(["jane-doe@example.com"])

      variants.each { described_class.hit!(:password_reset_per_email, it) }

      expect(described_class.hit!(:password_reset_per_email, "jane-doe@example.com")).to be(true)
    end

    it "counts the Unicode spellings of one address together" do
      ["jo\u00E3o@example.com", "Joa\u0303o@example.com", "JO\u00C3O@example.com"].each { described_class.hit!(:password_reset_per_email, it) }

      expect(described_class.hit!(:password_reset_per_email, "joa\u0303o@example.com")).to be(true)
    end

    it "keeps rules and identifiers separate" do
      3.times { described_class.hit!(:password_reset_per_email, "user@example.com") }

      expect(described_class.hit!(:password_reset_per_email, "other@example.com")).to be(false)
      expect(described_class.hit!(:login_per_email, "user@example.com")).to be(false)
    end

    it "resets after the period" do
      3.times { described_class.hit!(:password_reset_per_email, "user@example.com") }

      travel_to(61.minutes.from_now) do
        expect(described_class.hit!(:password_reset_per_email, "user@example.com")).to be(false)
      end
    end

    it "ignores a blank identifier" do
      expect(Array.new(5) { described_class.hit!(:password_reset_per_email, nil) }).to all(be(false))
    end

    it "counts a rule keyed on the email and IP pair per pair" do
      10.times { described_class.hit!(:login_per_email_and_ip, "User@Example.com", "203.0.113.10") }

      expect(described_class.hit!(:login_per_email_and_ip, "user@example.com", "203.0.113.11")).to be(false)
      expect(described_class.hit!(:login_per_email_and_ip, "user@example.com", "203.0.113.10")).to be(true)
    end

    it "ignores a pair with a blank part" do
      results = Array.new(11) { described_class.hit!(:login_per_email_and_ip, "user@example.com", nil) }

      expect(results).to all(be(false))
    end

    it "raises when the identifiers do not match the rule" do
      expect { described_class.hit!(:login_per_email_and_ip, "user@example.com") }.to raise_error(ArgumentError)
    end

    context "when the cache is unavailable" do
      let(:cache) { ActiveSupport::Cache::NullStore.new }

      it "does not block" do
        expect(Array.new(5) { described_class.hit!(:password_reset_per_email, "user@example.com") }).to all(be(false))
      end
    end

    it "does not store the identifier in clear" do
      expect(described_class.cache_key(:login_per_ip, "user@example.com")).not_to include("user@example.com")
    end

    context "with a rule keyed on the client network" do
      it "counts the IPv6 addresses of one /64 together, and other /64s apart" do
        10.times { described_class.hit!(:signup_per_ip, "2001:db8:1:2::a") }

        expect(described_class.hit!(:signup_per_ip, "2001:db8:1:3::a")).to be(false)
        expect(described_class.hit!(:signup_per_ip, "2001:db8:1:2::b")).to be(true)
      end

      it "counts IPv4 per address, and an IPv4-mapped IPv6 address as its IPv4" do
        10.times { described_class.hit!(:signup_per_ip, "203.0.113.10") }

        expect(described_class.hit!(:signup_per_ip, "203.0.113.11")).to be(false)
        expect(described_class.hit!(:signup_per_ip, "::ffff:203.0.113.10")).to be(true)
      end

      it "counts an unparsable identifier by its value" do
        10.times { described_class.hit!(:signup_per_ip, "not-an-ip") }

        expect(described_class.hit!(:signup_per_ip, "Not-An-IP ")).to be(true)
      end
    end

    context "with a rule keyed on the client block" do
      it "counts the IPv6 addresses of one /48 together, and IPv4 per address" do
        50.times { described_class.hit!(:signup_per_ip_block, "2001:db8:1:2::a") }

        expect(described_class.hit!(:signup_per_ip_block, "2001:db8:2::a")).to be(false)
        expect(described_class.hit!(:signup_per_ip_block, "2001:db8:1:ff::a")).to be(true)

        50.times { described_class.hit!(:signup_per_ip_block, "203.0.113.10") }
        expect(described_class.hit!(:signup_per_ip_block, "203.0.113.11")).to be(false)
      end
    end

    it "counts self-serve login attempts per IPv6 /64 and per IPv4 address" do
      30.times { described_class.hit!(:login_per_ip_network, "2001:db8:1:2::#{(it + 1).to_s(16)}") }

      expect(described_class.hit!(:login_per_ip_network, "2001:db8:1:2::ffff")).to be(true)
      expect(described_class.hit!(:login_per_ip_network, "2001:db8:1:3::a")).to be(false)

      30.times { described_class.hit!(:login_per_ip_network, "203.0.113.10") }
      expect(described_class.hit!(:login_per_ip_network, "203.0.113.11")).to be(false)
    end

    it "still counts IPv6 per address for a rule keyed on the IP" do
      30.times { described_class.hit!(:login_per_ip, "2001:db8:1:2::a") }

      expect(described_class.hit!(:login_per_ip, "2001:db8:1:2::b")).to be(false)
    end

    it "counts signup emails per mailbox key" do
      mailbox_key = Signups::ValidateEmailService.mailbox_key("jane+1@acme.com")

      3.times { described_class.hit!(:signup_email_per_hour, Signups::ValidateEmailService.mailbox_key("Jane+#{it}@Acme.com")) }

      expect(described_class.hit!(:signup_email_per_hour, Signups::ValidateEmailService.mailbox_key("j.ane@acme.com"))).to be(false)
      expect(described_class.hit!(:signup_email_per_hour, mailbox_key)).to be(true)
    end

    context "with the SCIM rules" do
      it "allows 600 requests per minute per token" do
        results = Array.new(601) { described_class.hit!(:scim_requests_per_token, "token-id") }

        expect(results.first(600)).to all(be(false))
        expect(results.last).to be(true)
        expect(described_class.hit!(:scim_requests_per_token, "other-token-id")).to be(false)
      end

      it "allows 30 failed authentications per 10 minutes per IP" do
        results = Array.new(31) { described_class.hit!(:scim_failed_auth_per_ip, "203.0.113.10") }

        expect(results.first(30)).to all(be(false))
        expect(results.last).to be(true)

        travel_to(11.minutes.from_now) do
          expect(described_class.hit!(:scim_failed_auth_per_ip, "203.0.113.10")).to be(false)
        end
      end

      it "allows 30 failed authentications per 10 minutes per IP and token id" do
        results = Array.new(31) { described_class.hit!(:scim_failed_auth_per_token, "203.0.113.10", "token-id") }

        expect(results.first(30)).to all(be(false))
        expect(results.last).to be(true)
        expect(described_class.hit!(:scim_failed_auth_per_token, "203.0.113.10", "other-token-id")).to be(false)
        expect(described_class.hit!(:scim_failed_auth_per_token, "203.0.113.11", "token-id")).to be(false)

        travel_to(11.minutes.from_now) do
          expect(described_class.hit!(:scim_failed_auth_per_token, "203.0.113.10", "token-id")).to be(false)
        end
      end

      it "counts the failed authentications of one IPv6 /64 together" do
        30.times { described_class.hit!(:scim_failed_auth_per_ip, "2001:db8::1") }
        30.times { described_class.hit!(:scim_failed_auth_per_token, "2001:db8::1", "token-id") }

        expect(described_class.hit!(:scim_failed_auth_per_ip, "2001:db8::2")).to be(true)
        expect(described_class.hit!(:scim_failed_auth_per_token, "2001:db8::2", "token-id")).to be(true)
        expect(described_class.hit!(:scim_failed_auth_per_ip, "2001:db8:0:1::1")).to be(false)
      end

      it "allows 300 failed authentications per 10 minutes per IPv6 /48, whatever the /64" do
        results = Array.new(301) { described_class.hit!(:scim_failed_auth_per_ip_block, "2001:db8:1:#{it.to_s(16)}::1") }

        expect(results.first(300)).to all(be(false))
        expect(results.last).to be(true)
        expect(described_class.hit!(:scim_failed_auth_per_ip_block, "2001:db8:2::1")).to be(false)
      end
    end

    it "records no window end for a rule without retry_after" do
      described_class.hit!(:login_per_email, "user@example.com")

      expect(cache.read("#{described_class.cache_key(:login_per_email, "user@example.com")}:reset_at")).to be_nil
    end
  end

  it "keys every signup rule on a client network, a client block or an email, never on a raw IP" do
    signup_rules = described_class::RULES.select { |name, _| name.start_with?("signup_") }

    expect(signup_rules.values.map(&:identifier).uniq).to match_array(%i[ip_network ip_block email])
  end

  describe ".retry_after" do
    let(:opened_at) { Time.zone.parse("2026-12-10 10:00:00") }

    it "answers the seconds left until the window opened by the first hit resets" do
      travel_to(opened_at) do
        described_class.hit!(:scim_requests_per_token, "token-id")

        expect(described_class.retry_after(:scim_requests_per_token, "token-id")).to eq(60)
      end

      travel_to(opened_at + 40.seconds) do
        expect(described_class.retry_after(:scim_requests_per_token, "token-id")).to eq(20)
      end
    end

    it "rounds the seconds left up, so a client that waits that long is not refused once more" do
      travel_to(opened_at + 0.9.seconds, with_usec: true) { described_class.hit!(:scim_requests_per_token, "token-id") }

      travel_to(opened_at + 30.seconds) do
        # The window ends at 10:01:00.9, 30.9 seconds later.
        expect(described_class.retry_after(:scim_requests_per_token, "token-id")).to eq(31)
      end
    end

    it "answers the seconds left for a longer rule" do
      travel_to(opened_at) { described_class.hit!(:scim_failed_auth_per_ip, "203.0.113.10") }

      travel_to(opened_at + 9.minutes) do
        expect(described_class.retry_after(:scim_failed_auth_per_ip, "203.0.113.10")).to eq(60)
      end
    end

    it "keeps the window end of the first hit" do
      travel_to(opened_at) { described_class.hit!(:scim_requests_per_token, "token-id") }

      travel_to(opened_at + 30.seconds) do
        described_class.hit!(:scim_requests_per_token, "token-id")

        expect(described_class.retry_after(:scim_requests_per_token, "token-id")).to eq(30)
      end
    end

    context "when the recorded window end is already past" do
      before do
        allow(cache).to receive(:read).and_call_original
        allow(cache).to receive(:read).with(/:reset_at\z/).and_return((opened_at + 55.seconds).to_f)
      end

      it "answers at least one second" do
        travel_to(opened_at) { described_class.hit!(:scim_requests_per_token, "token-id") }

        travel_to(opened_at + 60.seconds) do
          expect(described_class.retry_after(:scim_requests_per_token, "token-id")).to eq(1)
        end
      end
    end

    context "when the recorded window end is further than the rule period" do
      before do
        allow(cache).to receive(:read).and_call_original
        # Written by a process whose clock runs 5 seconds ahead.
        allow(cache).to receive(:read).with(/:reset_at\z/).and_return((opened_at + 65.seconds).to_f)
      end

      it "answers at most the rule period" do
        travel_to(opened_at) do
          described_class.hit!(:scim_requests_per_token, "token-id")

          expect(described_class.retry_after(:scim_requests_per_token, "token-id")).to eq(60)
        end
      end
    end

    it "refuses a rule that records no window end" do
      expect { described_class.retry_after(:login_per_email, "user@example.com") }.to raise_error(ArgumentError)
    end

    it "answers the rule period when no window is open" do
      expect(described_class.retry_after(:scim_failed_auth_per_ip, "203.0.113.10")).to eq(600)
    end

    context "with a blank identifier" do
      before { allow(cache).to receive(:read).and_call_original }

      it "answers the rule period without reading the store" do
        expect(described_class.retry_after(:scim_requests_per_token, nil)).to eq(60)
        expect(cache).not_to have_received(:read)
      end
    end

    context "when the cache is unavailable" do
      let(:cache) { ActiveSupport::Cache::NullStore.new }

      it "answers the rule period" do
        described_class.hit!(:scim_requests_per_token, "token-id")

        expect(described_class.retry_after(:scim_requests_per_token, "token-id")).to eq(60)
      end
    end
  end

  describe ".at_limit?" do
    it "answers whether one more attempt would go over the limit, without recording one" do
      9.times { described_class.hit!(:signup_per_ip, "203.0.113.10") }
      expect(described_class.at_limit?(:signup_per_ip, "203.0.113.10")).to be(false)

      described_class.hit!(:signup_per_ip, "203.0.113.10")
      expect(Array.new(2) { described_class.at_limit?(:signup_per_ip, "203.0.113.10") }).to eq([true, true])
      expect(described_class.hit!(:signup_per_ip, "203.0.113.10")).to be(true)
    end

    it "answers false for a blank identifier" do
      expect(described_class.at_limit?(:signup_per_ip, nil)).to be(false)
    end
  end

  describe ".first_in_period?" do
    it "answers true once per name and period" do
      expect(Array.new(2) { described_class.first_in_period?("alert", 10.minutes) }).to eq([true, false])
      expect(described_class.first_in_period?("other_alert", 10.minutes)).to be(true)

      travel_to(11.minutes.from_now) { expect(described_class.first_in_period?("alert", 10.minutes)).to be(true) }
    end

    context "when the store fails" do
      before { allow(cache).to receive(:write).and_return(nil) }

      it "answers true, so an alert is never silenced by an outage" do
        expect(Array.new(2) { described_class.first_in_period?("alert", 10.minutes) }).to eq([true, true])
      end
    end
  end

  describe ".reset!" do
    it "clears the counter" do
      10.times { described_class.hit!(:login_per_email, "user@example.com") }

      described_class.reset!(:login_per_email, "user@example.com")

      expect(described_class.hit!(:login_per_email, "user@example.com")).to be(false)
    end

    it "clears the window end used by retry_after" do
      opened_at = Time.zone.parse("2026-12-10 10:00:00")
      travel_to(opened_at) { described_class.hit!(:scim_requests_per_token, "token-id") }

      travel_to(opened_at + 40.seconds) do
        described_class.reset!(:scim_requests_per_token, "token-id")
        expect(described_class.retry_after(:scim_requests_per_token, "token-id")).to eq(60)

        described_class.hit!(:scim_requests_per_token, "token-id")
        expect(described_class.retry_after(:scim_requests_per_token, "token-id")).to eq(60)
      end
    end
  end

  describe ".store" do
    before { described_class.store = nil }

    it "defaults to the throttling Redis" do
      expect(described_class.store).to be(described_class::DEFAULT_STORE.value)
    end
  end
end
