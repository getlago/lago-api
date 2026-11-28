# frozen_string_literal: true

require "rails_helper"

# Failures must raise for `raise_error` to see them.
RSpec.describe "have_produced matcher", aggregate_failures: false do # rubocop:disable RSpec/DescribeClass
  let(:wallet) { build_stubbed(:wallet) }
  let(:other_wallet) { build_stubbed(:wallet) }

  before { allow(Utils::ActivityLog).to receive(:produce) }

  it "matches a log of the type for the object, without options" do
    Utils::ActivityLog.produce(wallet, "wallet.created")

    expect(Utils::ActivityLog).to have_produced("wallet.created").with(wallet)
    expect(Utils::ActivityLog).not_to have_produced("wallet.created").with(other_wallet)
    expect(Utils::ActivityLog).not_to have_produced("wallet.updated")
  end

  it "matches the after_commit option" do
    Utils::ActivityLog.produce(wallet, "wallet.created", after_commit: true)

    expect(Utils::ActivityLog).to have_produced("wallet.created").with(wallet).after_commit
    expect(Utils::ActivityLog).to have_produced("wallet.created").with(wallet).after_commit(true)
    expect(Utils::ActivityLog).not_to have_produced("wallet.created").with(wallet).not_after_commit
    expect { expect(Utils::ActivityLog).to have_produced("wallet.created").with(wallet) }
      .to raise_error(RSpec::Expectations::ExpectationNotMetError)
  end

  it "matches the after_commit option that produce_after_commit passes" do
    allow(Utils::ActivityLog).to receive(:produce_after_commit).and_call_original

    Utils::ActivityLog.produce_after_commit(wallet, "wallet.created")

    expect(Utils::ActivityLog).to have_produced("wallet.created").with(wallet).after_commit
  end

  it "matches the other options" do
    Utils::ActivityLog.produce(wallet, "wallet.updated", after_commit: true, changes: {"name" => %w[a b]})

    expect(Utils::ActivityLog).to have_produced("wallet.updated").with(wallet).after_commit
      .with_options(changes: {"name" => %w[a b]})
    expect { expect(Utils::ActivityLog).to have_produced("wallet.updated").with(wallet).with_options(changes: {}) }
      .to raise_error(RSpec::Expectations::ExpectationNotMetError)
  end

  it "counts the logs" do
    Utils::ActivityLog.produce(wallet, "wallet.created")
    Utils::ActivityLog.produce(wallet, "wallet.updated", after_commit: true)

    expect(Utils::ActivityLog).to have_produced.twice
    expect(Utils::ActivityLog).to have_produced.exactly(2).times
    expect(Utils::ActivityLog).to have_produced("wallet.created").once
    expect { expect(Utils::ActivityLog).to have_produced.once }
      .to raise_error(RSpec::Expectations::ExpectationNotMetError)
  end

  it "refuses a log of the type in a negation, whatever the object and the options" do
    Utils::ActivityLog.produce(wallet, "wallet.updated", after_commit: true, changes: {})

    expect { expect(Utils::ActivityLog).not_to have_produced("wallet.updated") }
      .to raise_error(RSpec::Mocks::MockExpectationError)
    expect { expect(Utils::ActivityLog).not_to have_produced("wallet.updated").after_commit }
      .to raise_error(RSpec::Mocks::MockExpectationError)
    expect { expect(Utils::ActivityLog).not_to have_produced }
      .to raise_error(RSpec::Mocks::MockExpectationError)
  end

  it "matches no log at all in a negation" do
    expect(Utils::ActivityLog).not_to have_produced
  end

  context "when produce runs" do
    let(:wallet) { create(:wallet) }

    before { allow(Utils::ActivityLog).to receive(:produce).and_call_original }

    it "refuses a sent log in a negation" do
      Utils::ActivityLog.produce(wallet, "wallet.updated", changes: {})

      expect { expect(Utils::ActivityLog).not_to have_produced("wallet.updated") }
        .to raise_error(RSpec::Expectations::ExpectationNotMetError, /expected no 'wallet.updated', sent: wallet.updated/)
      expect { expect(Utils::ActivityLog).not_to have_produced("wallet.updated").with(wallet).with_options(changes: {}) }
        .to raise_error(RSpec::Expectations::ExpectationNotMetError)
      expect(Utils::ActivityLog).not_to have_produced("wallet.updated").with(other_wallet)
      expect(Utils::ActivityLog).not_to have_produced("wallet.updated").after_commit
      expect(Utils::ActivityLog).not_to have_produced("wallet.created")
    end

    it "accepts in a negation a call that sends nothing, around a failed result or without a record" do
      Utils::ActivityLog.produce(wallet, "wallet.updated") { BaseService::Result.new.not_found_failure!(resource: "wallet") }
      Utils::ActivityLog.produce(nil, "wallet.created") { BaseService::Result.new }

      expect(Utils::ActivityLog).to have_produced.twice
      expect(Utils::ActivityLog).not_to have_produced
    end
  end

  it "fails on a type missing from the activity types, also in a negation" do
    expect { expect(Utils::ActivityLog).to have_produced("wallet.unknown") }
      .to raise_error(RSpec::Expectations::ExpectationNotMetError, /'wallet.unknown' is not in/)
    expect { expect(Utils::ActivityLog).not_to have_produced("wallet.unknown") }
      .to raise_error(RSpec::Expectations::ExpectationNotMetError, /'wallet.unknown' is not in/)
  end
end
