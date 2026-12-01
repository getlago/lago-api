# frozen_string_literal: true

require "cop_helper"

RSpec.describe Cops::EnqueueAfterCommitCop, :config do
  let(:message) { "Use `perform_after_commit`: a job enqueued with `perform_later` inside a transaction, even one opened by a caller, can run before the commit." }
  let(:transaction_message) { "Do not call `%s` inside a transaction: the job can run before the commit. Use an `after_commit {}` block." }

  it "registers an offense and corrects perform_later inside a transaction" do
    expect_offense(<<~RUBY)
      ActiveRecord::Base.transaction do
        plan.update!(pending_deletion: true)
        Plans::DestroyJob.perform_later(plan)
                          ^^^^^^^^^^^^^ #{message}
      end
    RUBY

    expect_correction(<<~RUBY)
      ActiveRecord::Base.transaction do
        plan.update!(pending_deletion: true)
        Plans::DestroyJob.perform_after_commit(plan)
      end
    RUBY
  end

  it "registers an offense and corrects perform_later outside a transaction" do
    expect_offense(<<~RUBY)
      def call
        SendWebhookJob.perform_later("customer.updated", customer)
                       ^^^^^^^^^^^^^ #{message}
      end
    RUBY

    expect_correction(<<~RUBY)
      def call
        SendWebhookJob.perform_after_commit("customer.updated", customer)
      end
    RUBY
  end

  it "registers an offense and corrects a configured job" do
    expect_offense(<<~RUBY)
      self.class.set(wait: 3.seconds).perform_later(invoice)
                                      ^^^^^^^^^^^^^ #{message}
    RUBY

    expect_correction(<<~RUBY)
      self.class.set(wait: 3.seconds).perform_after_commit(invoice)
    RUBY
  end

  it "registers an offense and corrects a job held in a variable" do
    expect_offense(<<~RUBY)
      resource[:job].perform_later
                     ^^^^^^^^^^^^^ #{message}
    RUBY

    expect_correction(<<~RUBY)
      resource[:job].perform_after_commit
    RUBY
  end

  it "registers an offense without correction when the job is read" do
    expect_offense(<<~RUBY)
      job = Invoices::UpdateJob.perform_later(invoice)
                                ^^^^^^^^^^^^^ #{message}
    RUBY

    expect_no_corrections
  end

  it "registers an offense for perform_all_later and deliver_later inside a transaction" do
    expect_offense(<<~RUBY, message_all: format(transaction_message, "perform_all_later"), message_mail: format(transaction_message, "deliver_later"))
      wallet.with_lock do
        ApplicationJob.perform_all_later(jobs)
                       ^^^^^^^^^^^^^^^^^ %{message_all}
        InvoiceMailer.with(invoice: invoice).created.deliver_later
                                                     ^^^^^^^^^^^^^ %{message_mail}
      end
    RUBY

    expect_no_corrections
  end

  it "does not register an offense for perform_all_later and deliver_later outside a transaction" do
    expect_no_offenses(<<~RUBY)
      ActiveRecord::Base.transaction do
        def enqueue
          ApplicationJob.perform_all_later(jobs)
        end
      end
      InvoiceMailer.with(invoice: invoice).created.deliver_later
    RUBY
  end

  it "does not register an offense inside an after_commit block" do
    expect_no_offenses(<<~RUBY)
      ActiveRecord::Base.transaction do
        after_commit do
          Plans::DestroyJob.perform_later(plan)
          InvoiceMailer.with(invoice: invoice).created.deliver_later
        end
      end
    RUBY
  end

  it "does not register an offense for perform_after_commit or a call without a receiver" do
    expect_no_offenses(<<~RUBY)
      Plans::DestroyJob.perform_after_commit(plan)

      def self.perform_after_commit(...)
        AfterCommitEverywhere.after_commit { perform_later(...) }
      end
    RUBY
  end
end
