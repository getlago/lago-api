# frozen_string_literal: true

require "cop_helper"

RSpec.describe Cops::ActivityLogHaveProducedCop, :config do
  it "registers an offense for have_received on the activity log" do
    expect_offense(<<~RUBY)
      expect(Utils::ActivityLog).to have_received(:produce).with(wallet, "wallet.created")
      ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ Check activity logs with `have_produced` instead of `have_received`.
    RUBY
  end

  it "registers an offense for a negated have_received with a count" do
    expect_offense(<<~RUBY)
      expect(::Utils::ActivityLog).not_to have_received(:produce_after_commit).once
      ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ Check activity logs with `have_produced` instead of `have_received`.
    RUBY
  end

  it "registers an offense for to_not" do
    expect_offense(<<~RUBY)
      expect(Utils::ActivityLog).to_not have_received(:produce)
      ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ Check activity logs with `have_produced` instead of `have_received`.
    RUBY
  end

  it "accepts have_produced" do
    expect_no_offenses(<<~RUBY)
      expect(Utils::ActivityLog).to have_produced("wallet.created").with(wallet).after_commit
      expect(Utils::ActivityLog).not_to have_produced
    RUBY
  end

  it "accepts have_received on other classes" do
    expect_no_offenses(<<~RUBY)
      expect(Utils::EmailActivityLog).to have_received(:produce)
      expect(ActivityLog).to have_received(:produce)
    RUBY
  end
end
