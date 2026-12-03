# frozen_string_literal: true

require "cop_helper"

RSpec.describe Cops::EnqueueAfterCommitCop, :config do
  def message(method, replacement)
    "Use `#{replacement}`: `#{method}` inside a transaction, even one opened by a caller, can enqueue before the commit."
  end

  it "registers an offense and corrects perform_later inside a transaction" do
    expect_offense(<<~RUBY)
      ActiveRecord::Base.transaction do
        plan.update!(pending_deletion: true)
        Plans::DestroyJob.perform_later(plan)
                          ^^^^^^^^^^^^^ #{message("perform_later", "perform_after_commit")}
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
                       ^^^^^^^^^^^^^ #{message("perform_later", "perform_after_commit")}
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
                                      ^^^^^^^^^^^^^ #{message("perform_later", "perform_after_commit")}
    RUBY

    expect_correction(<<~RUBY)
      self.class.set(wait: 3.seconds).perform_after_commit(invoice)
    RUBY
  end

  it "registers an offense and corrects a job held in a variable" do
    expect_offense(<<~RUBY)
      resource[:job].perform_later
                     ^^^^^^^^^^^^^ #{message("perform_later", "perform_after_commit")}
    RUBY

    expect_correction(<<~RUBY)
      resource[:job].perform_after_commit
    RUBY
  end

  it "registers an offense and corrects perform_all_later" do
    expect_offense(<<~RUBY)
      ApplicationJob.perform_all_later(jobs)
                     ^^^^^^^^^^^^^^^^^ #{message("perform_all_later", "perform_all_after_commit")}
    RUBY

    expect_correction(<<~RUBY)
      ApplicationJob.perform_all_after_commit(jobs)
    RUBY
  end

  it "registers an offense and corrects deliver_later" do
    expect_offense(<<~RUBY)
      wallet.with_lock do
        CreditNoteMailer.with(credit_note: credit_note).created.deliver_later(wait: 3.seconds)
                                                                ^^^^^^^^^^^^^ #{message("deliver_later", "deliver_after_commit")}
      end
    RUBY

    expect_correction(<<~RUBY)
      wallet.with_lock do
        CreditNoteMailer.with(credit_note: credit_note).created.deliver_after_commit(wait: 3.seconds)
      end
    RUBY
  end

  it "registers an offense without correction when the enqueued value is read" do
    expect_offense(<<~RUBY)
      job = Invoices::UpdateJob.perform_later(invoice)
                                ^^^^^^^^^^^^^ #{message("perform_later", "perform_after_commit")}
      count = ApplicationJob.perform_all_later(jobs)
                             ^^^^^^^^^^^^^^^^^ #{message("perform_all_later", "perform_all_after_commit")}
    RUBY

    expect_no_corrections
  end

  it "registers an offense without correction when the enqueued value is read through a block, a condition or a fallback" do
    expect_offense(<<~RUBY)
      jobs = invoices.map { |invoice| FooJob.perform_later(invoice) }
                                             ^^^^^^^^^^^^^ #{message("perform_later", "perform_after_commit")}
      log("enqueued") if FooJob.perform_later(invoice)
                                ^^^^^^^^^^^^^ #{message("perform_later", "perform_after_commit")}
      FooJob.perform_later(invoice) || fallback
             ^^^^^^^^^^^^^ #{message("perform_later", "perform_after_commit")}
    RUBY

    expect_no_corrections
  end

  it "corrects the last statement of a method, a transaction or an each block" do
    expect_offense(<<~RUBY)
      def call
        ActiveRecord::Base.transaction do
          invoices.each { |invoice| FooJob.perform_later(invoice) if invoice.draft? }
                                           ^^^^^^^^^^^^^ #{message("perform_later", "perform_after_commit")}
        end
        FooJob.perform_later(invoice)
               ^^^^^^^^^^^^^ #{message("perform_later", "perform_after_commit")}
      end
    RUBY

    expect_correction(<<~RUBY)
      def call
        ActiveRecord::Base.transaction do
          invoices.each { |invoice| FooJob.perform_after_commit(invoice) if invoice.draft? }
        end
        FooJob.perform_after_commit(invoice)
      end
    RUBY
  end

  it "does not register an offense inside an after_commit block" do
    expect_no_offenses(<<~RUBY)
      ActiveRecord::Base.transaction do
        after_commit do
          Plans::DestroyJob.perform_later(plan)
          ApplicationJob.perform_all_later(jobs)
          InvoiceMailer.with(invoice: invoice).created.deliver_later
        end
      end
    RUBY
  end

  it "does not register an offense for the after-commit forms, ActiveJob or a call without a receiver" do
    expect_no_offenses(<<~RUBY)
      Plans::DestroyJob.perform_after_commit(plan)
      ApplicationJob.perform_all_after_commit(jobs)
      InvoiceMailer.with(invoice: invoice).created.deliver_after_commit
      ActiveJob.perform_all_later(jobs)

      def self.perform_after_commit(...)
        AfterCommitEverywhere.after_commit { perform_later(...) }
      end
    RUBY
  end
end
