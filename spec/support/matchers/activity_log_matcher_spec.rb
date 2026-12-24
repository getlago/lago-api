# frozen_string_literal: true

require "rails_helper"

# Failures must raise for `raise_error` to see them.
RSpec.describe "have_produced matcher", aggregate_failures: false do # rubocop:disable RSpec/DescribeClass
  let(:wallet) { create(:wallet) }
  let(:other_wallet) { create(:wallet) }

  it "matches a log of the type for the object, sent right away" do
    Utils::ActivityLog.produce(wallet, "wallet.created")

    expect(Utils::ActivityLog).to have_produced("wallet.created").with(wallet)
    expect(Utils::ActivityLog).to have_produced("wallet.created").with(wallet).not_after_commit
    expect(Utils::ActivityLog).not_to have_produced("wallet.created").with(other_wallet)
    expect(Utils::ActivityLog).not_to have_produced("wallet.updated")
    expect { expect(Utils::ActivityLog).to have_produced("wallet.created").with(wallet).after_commit }
      .to raise_error(RSpec::Expectations::ExpectationNotMetError, /Sent logs: wallet.created for/)
  end

  it "matches a log sent after the commit" do
    Utils::ActivityLog.produce_after_commit(wallet, "wallet.created")

    expect(Utils::ActivityLog).to have_produced("wallet.created").with(wallet).after_commit
    expect(Utils::ActivityLog).to have_produced("wallet.created").with(wallet).after_commit(true)
    expect(Utils::ActivityLog).not_to have_produced("wallet.created").with(wallet).not_after_commit
    expect { expect(Utils::ActivityLog).to have_produced("wallet.created").with(wallet) }
      .to raise_error(RSpec::Expectations::ExpectationNotMetError)
  end

  it "records nothing when the transaction rolls back" do
    ActiveRecord::Base.transaction(requires_new: true) do
      Utils::ActivityLog.produce_after_commit(wallet, "wallet.created")
      raise ActiveRecord::Rollback
    end

    expect(Utils::ActivityLog).not_to have_produced
  end

  it "matches the other options when they are given" do
    Utils::ActivityLog.produce(wallet, "wallet.updated", after_commit: true, changes: {"name" => %w[a b]})

    expect(Utils::ActivityLog).to have_produced("wallet.updated").with(wallet).after_commit
    expect(Utils::ActivityLog).to have_produced("wallet.updated").with(wallet).after_commit
      .with_options(changes: {"name" => %w[a b]})
    expect { expect(Utils::ActivityLog).to have_produced("wallet.updated").after_commit.with_options(changes: {}) }
      .to raise_error(RSpec::Expectations::ExpectationNotMetError)
  end

  it "counts the logs" do
    Utils::ActivityLog.produce(wallet, "wallet.created")
    Utils::ActivityLog.produce(wallet, "wallet.updated", changes: {})

    expect(Utils::ActivityLog).to have_produced.twice
    expect(Utils::ActivityLog).to have_produced.exactly(2).times
    expect(Utils::ActivityLog).to have_produced("wallet.created").once
    expect { expect(Utils::ActivityLog).to have_produced.once }
      .to raise_error(RSpec::Expectations::ExpectationNotMetError, /1 time\(s\), got 2/)
  end

  it "refuses a log of the type in a negation, whatever the object and the options" do
    Utils::ActivityLog.produce(wallet, "wallet.updated", after_commit: true, changes: {})

    expect { expect(Utils::ActivityLog).not_to have_produced("wallet.updated") }
      .to raise_error(RSpec::Expectations::ExpectationNotMetError, /Sent logs: wallet.updated for/)
    expect { expect(Utils::ActivityLog).not_to have_produced("wallet.updated").with(wallet).with_options(changes: {}) }
      .to raise_error(RSpec::Expectations::ExpectationNotMetError)
    expect { expect(Utils::ActivityLog).not_to have_produced }
      .to raise_error(RSpec::Expectations::ExpectationNotMetError)
    expect(Utils::ActivityLog).not_to have_produced("wallet.updated").with(other_wallet)
    expect(Utils::ActivityLog).not_to have_produced("wallet.updated").not_after_commit
  end

  it "ignores a call that sends nothing, around a failed result or without a record" do
    Utils::ActivityLog.produce(wallet, "wallet.updated") { BaseService::Result.new.not_found_failure!(resource: "wallet") }
    Utils::ActivityLog.produce(nil, "wallet.created") { BaseService::Result.new }

    expect(Utils::ActivityLog).not_to have_produced
    expect { expect(Utils::ActivityLog).to have_produced("wallet.updated") }
      .to raise_error(RSpec::Expectations::ExpectationNotMetError, /Sent logs: none/)
  end

  it "refuses an option it does not check, a count in a negation, another target and a nil record" do
    expect { have_produced("wallet.updated").with_options(chnages: {}) }
      .to raise_error(ArgumentError, /cannot check chnages/)
    expect { have_produced("wallet.updated").with_options(after_commit: true) }
      .to raise_error(ArgumentError, /use .after_commit/)
    expect { expect(Utils::ActivityLog).not_to have_produced("wallet.updated").once }
      .to raise_error(ArgumentError, /count in a negation/)
    expect { expect(Utils::SecurityLog).not_to have_produced("wallet.updated") }
      .to raise_error(ArgumentError, /not Utils::SecurityLog/)
    expect { have_produced("wallet.updated").with(nil) }
      .to raise_error(ArgumentError, /expects a record, got nil/)
  end

  it "fails on a type missing from the activity types, also in a negation" do
    expect { expect(Utils::ActivityLog).to have_produced("wallet.unknown") }
      .to raise_error(RSpec::Expectations::ExpectationNotMetError, /'wallet.unknown' is not in/)
    expect { expect(Utils::ActivityLog).not_to have_produced("wallet.unknown") }
      .to raise_error(RSpec::Expectations::ExpectationNotMetError, /'wallet.unknown' is not in/)
  end
end
