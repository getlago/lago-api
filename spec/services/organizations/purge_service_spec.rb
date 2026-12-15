# frozen_string_literal: true

require "rails_helper"

RSpec.describe Organizations::PurgeService do
  subject(:result) { described_class.call(organization:, time_budget:) }

  let(:organization) { create(:organization) }
  let(:time_budget) { 10.minutes }
  let(:customer) { create(:customer, organization:) }

  it "answers not found without an organization" do
    expect(described_class.call(organization: nil, time_budget:).error.error_code).to eq("organization_not_found")
  end

  it "refuses to run inside a transaction" do
    expect { ApplicationRecord.transaction { result } }.to raise_error(ArgumentError, "must not be called inside a transaction")
  end

  context "with a production whose sandbox still exists" do
    let(:organization) { create(:organization, :with_sandbox) }

    before { customer }

    it "refuses to purge it, and deletes nothing" do
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("sandbox_not_purged")
      expect(Customer.exists?(customer.id)).to be(true)
    end

    it "purges the sandbox, then the production" do
      sandbox = organization.sandbox_organization
      sandbox_result = described_class.call(organization: sandbox, time_budget:)

      expect(sandbox_result.finished).to be(true)
      expect(Organization.exists?(sandbox.id)).to be(false)
      expect(Organization.exists?(organization.id)).to be(true)
      expect(Customer.exists?(customer.id)).to be(true)

      expect(result.finished).to be(true)
      expect(Organization.exists?(organization.id)).to be(false)
    end
  end

  context "when the time budget is spent" do
    let(:time_budget) { 0 }

    before { customer }

    it "stops before deleting anything, and a later call finishes the purge", transaction: false do
      expect(result).to be_success
      expect(result.finished).to be(false)
      expect(result.deleted_counts).to eq({})
      expect(Customer.exists?(customer.id)).to be(true)

      resumed = described_class.call(organization:, time_budget: 1.minute)

      expect(resumed.finished).to be(true)
      expect(resumed.deleted_counts).to include("customers" => 1)
      expect(Organization.exists?(organization.id)).to be(false)
    end
  end

  context "when another run holds the organization", transaction: false do
    before { customer }

    it "refuses to run, and deletes nothing" do
      held = Queue.new
      release = Queue.new
      holder = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Organization.with_advisory_lock("organization_purge_#{organization.id}") do
            held << true
            release.pop
          end
        end
      end
      held.pop

      expect(result.error).to be_a(BaseService::ConflictFailure)
      expect(result.error.code).to eq("purge_in_progress")
      expect(Customer.exists?(customer.id)).to be(true)
    ensure
      release << true
      holder.join
    end
  end

  context "with an attachment whose blob another organization also holds" do
    let(:other_organization) { create(:organization) }

    before do
      organization.logo.attach(io: StringIO.new("logo"), filename: "logo.png", content_type: "image/png")
      other_organization.logo.attach(organization.logo.blob)
    end

    it "deletes the attachment and keeps the blob with its file" do
      blob = organization.logo.blob

      expect(result.finished).to be(true)
      expect(ActiveStorage::Attachment.where(record: organization)).to be_empty
      expect(other_organization.reload.logo.blob).to eq(blob)
      expect(blob.service.exist?(blob.key)).to be(true)
    end
  end

  context "when deleting a file fails" do
    before do
      organization.logo.attach(io: StringIO.new("logo"), filename: "logo.png", content_type: "image/png")
      allow(organization.logo.blob.service).to receive(:delete).and_raise(Errno::ECONNRESET)
    end

    it "keeps the attachment, so a later call deletes the file" do
      blob = organization.logo.blob

      expect { result }.to raise_error(Errno::ECONNRESET)
      expect(ActiveStorage::Attachment.where(record: organization).count).to eq(1)
      expect(ActiveStorage::Blob.exists?(blob.id)).to be(true)

      allow(blob.service).to receive(:delete).and_call_original
      resumed = described_class.call(organization:, time_budget:)

      expect(resumed.finished).to be(true)
      expect(ActiveStorage::Blob.exists?(blob.id)).to be(false)
      expect(blob.service.exist?(blob.key)).to be(false)
    end
  end

  context "when a previous run swept part of the versions", :versioning, cache: :memory do
    let(:swept) { create(:customer_applied_tax, customer:).tap(&:destroy!) }
    let(:left) { create(:customer_applied_tax, customer:).tap(&:destroy!) }

    before do
      swept
      Rails.cache.write("organizations/purge/#{organization.id}/versions_cursor", detached_version_ids(swept).max)
      left
    end

    it "sweeps the versions after the last one it read" do
      expect(result.finished).to be(true)
      expect(PaperTrail::Version.where(id: detached_version_ids(swept))).to be_present
      expect(PaperTrail::Version.where(id: detached_version_ids(left))).to be_empty
    end

    def detached_version_ids(applied_tax)
      PaperTrail::Version.where(item_type: "Customer::AppliedTax", item_id: applied_tax.id).ids
    end
  end

  # The `create` version of a row written before its table had `organization_id` names no organization: only the
  # `destroy` version of the same row does.
  context "with a deleted row whose older version does not name the organization" do
    let(:other_organization) { create(:organization) }
    let(:version_ids) { insert_versions(organization) }
    let(:other_version_ids) { insert_versions(other_organization) }

    before do
      version_ids
      other_version_ids
    end

    it "deletes every version of the row and keeps those of the other organization" do
      expect(result.finished).to be(true)
      expect(PaperTrail::Version.where(id: version_ids)).to be_empty
      expect(PaperTrail::Version.where(id: other_version_ids).count).to eq(2)
    end

    def insert_versions(organization)
      item_id = SecureRandom.uuid
      versions = [
        {event: "create", object: nil, object_changes: {"id" => [nil, item_id], "tax_id" => [nil, SecureRandom.uuid]}},
        {event: "destroy", object: {"id" => item_id, "organization_id" => organization.id}, object_changes: nil}
      ]
      versions.map { PaperTrail::Version.create!(item_type: "Customer::AppliedTax", item_id:, **it).id }
    end
  end

  context "when deleting a row of a late table writes a row of an earlier one", transaction: false do
    let(:add_on) { create(:add_on, organization:) }

    before do
      add_on
      ActiveRecord::Base.connection.execute(<<~SQL)
        CREATE FUNCTION purge_spec_late_row() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
          INSERT INTO webhook_endpoints (organization_id, webhook_url, created_at, updated_at)
          VALUES (OLD.organization_id, 'https://late.example.com', now(), now());
          RETURN OLD;
        END
        $$;
        CREATE TRIGGER purge_spec_late_row AFTER DELETE ON add_ons FOR EACH ROW EXECUTE FUNCTION purge_spec_late_row();
      SQL
    end

    after do
      ActiveRecord::Base.connection.execute(<<~SQL)
        DROP TRIGGER IF EXISTS purge_spec_late_row ON add_ons;
        DROP FUNCTION IF EXISTS purge_spec_late_row();
      SQL
    end

    it "walks the plan again and deletes that row" do
      plan = Organizations::Purge::Plan.new
      expect(plan.tables.index("webhook_endpoints")).to be < plan.tables.index("add_ons")

      expect(result.finished).to be(true)
      expect(result.deleted_counts).to include("add_ons" => 1)
      expect(WebhookEndpoint.where(webhook_url: "https://late.example.com")).to be_empty
      expect(Organization.exists?(organization.id)).to be(false)
    end
  end

  context "when the time budget ends in the middle of a table", transaction: false do
    subject(:result) { described_class.call(organization:, time_budget:, batch_size: 1) }

    let(:customers) { create_pair(:customer, organization:) }
    let(:clock) { {now: 0.0} }
    # The clock passes the budget of the first call once it deletes a customer, and stays there.
    let(:subscriber) do
      ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        clock[:now] = 1.hour.to_f if payload[:sql].include?('DELETE FROM "customers"')
      end
    end

    before do
      customers
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { clock[:now] }
      subscriber
    end

    after { ActiveSupport::Notifications.unsubscribe(subscriber) }

    it "stops with a customer left, and a later call finishes the purge" do
      expect(result.finished).to be(false)
      expect(result.deleted_counts).to include("customers" => 1)
      expect(Customer.where(id: customers.map(&:id)).count).to eq(1)

      resumed = described_class.call(organization:, time_budget:, batch_size: 1)

      expect(resumed.finished).to be(true)
      expect(resumed.deleted_counts).to include("customers" => 1)
      expect(Customer.where(id: customers.map(&:id))).to be_empty
      expect(Organization.exists?(organization.id)).to be(false)
    end
  end

  context "with the deletion request of the organization" do
    let(:deletion_request) { create(:organization_deletion_request, organization:) }

    before { deletion_request }

    it "keeps it" do
      expect(result.finished).to be(true)
      expect(Organization.exists?(organization.id)).to be(false)
      expect(OrganizationDeletionRequest.exists?(deletion_request.id)).to be(true)
    end
  end

  # Every purged table holds a row of both organizations, built from its factory. The first one is purged one row per
  # batch, so every self reference and every deferred tombstone crosses a batch boundary.
  context "with a row of two organizations in every purged table", :versioning, transaction: false do
    subject(:result) { described_class.call(organization:, time_budget:, batch_size: 1) }

    # Tables whose first factory does not give a row of the default organization on its own, or reuses an integration
    # code that an earlier table already took. `billing_segments` has no model.
    let(:seeds) do
      {
        "agent_free_credit_grants" => ->(organization) {
          create(:agent_free_credit_grant, registration: Agents::Registration.find_by(organization:) || create(:agent_registration))
        },
        "billing_segments" => ->(organization) { insert_billing_segment(organization) },
        "charges" => ->(_) { create(:standard_charge) },
        "entitlement_subscription_feature_removals" => ->(_) {
          create(:subscription_feature_removal, entitlement_feature_id: create(:feature).id)
        },
        "events" => ->(organization) { create(:event, organization_id: organization.id) },
        "integration_customers" => ->(_) { create(:netsuite_customer) },
        "integration_mappings" => ->(_) { create(:netsuite_mapping) },
        "invoice_settlements" => ->(_) { create(:invoice_settlement, :with_payment) },
        "roles" => ->(organization) { create(:role, organization:) }
      }
    end

    let(:plan) { Organizations::Purge::Plan.new }
    let(:other_organization) { create(:organization) }

    before do
      [organization, other_organization].each { seed(it) }
    end

    it "deletes every row of the organization and keeps every row of the other one" do
      expect(tables_without_rows(organization)).to eq([])
      expect(tables_without_rows(other_organization)).to eq([])

      version_ids = owned_ids(organization, :version_types, PaperTrail::Version, :item_type, :item_id)
      detached_version_ids = snapshot_version_ids(organization) - version_ids
      attachment_ids = owned_ids(organization, :attachment_types, ActiveStorage::Attachment, :record_type, :record_id)
      blobs = ActiveStorage::Attachment.where(id: attachment_ids).map(&:blob)
      other_version_ids = owned_ids(other_organization, :version_types, PaperTrail::Version, :item_type, :item_id)
      other_detached_version_ids = snapshot_version_ids(other_organization) - other_version_ids
      other_attachment_ids = owned_ids(other_organization, :attachment_types, ActiveStorage::Attachment, :record_type, :record_id)
      other_blobs = ActiveStorage::Attachment.where(id: other_attachment_ids).map(&:blob)
      other_counts = counts(other_organization)
      purged_counts = counts(organization).select { |_, count| count.positive? }

      expect(version_ids).not_to be_empty
      expect(detached_version_ids.size).to eq(2) # the create and destroy versions of the applied tax
      expect(attachment_ids.size).to eq(2) # the invoice file and the organization logo

      expect(result.finished).to be(true)
      # The purge writes the tombstones of `record_deletions` as it goes.
      expect(result.deleted_counts.except("record_deletions")).to eq(
        purged_counts.except("record_deletions").merge(
          "versions" => version_ids.size + detached_version_ids.size,
          "active_storage_attachments" => 2,
          "active_storage_blobs" => 2
        )
      )
      expect(counts(organization).values.uniq).to eq([0])
      expect(Organization.exists?(organization.id)).to be(false)
      expect(PaperTrail::Version.where(id: version_ids + detached_version_ids)).to be_empty
      expect(ActiveStorage::Attachment.where(id: attachment_ids)).to be_empty
      expect(ActiveStorage::Blob.where(id: blobs.map(&:id))).to be_empty
      expect(blobs.map { it.service.exist?(it.key) }).to eq([false, false])

      expect(counts(other_organization)).to eq(other_counts)
      expect(Organization.exists?(other_organization.id)).to be(true)
      expect(PaperTrail::Version.where(id: other_version_ids + other_detached_version_ids).count)
        .to eq(other_version_ids.size + other_detached_version_ids.size)
      expect(ActiveStorage::Attachment.where(id: other_attachment_ids).count).to eq(2)
      expect(other_blobs.map { it.service.exist?(it.key) }).to eq([true, true])
    end

    def seed(organization)
      set_factory_default(:organization, organization)

      Organizations::Purge::TABLES.keys.sort.each do |table|
        next if count(table, organization).positive?

        if (seed = seeds[table])
          instance_exec(organization, &seed)
        else
          create(factory_for(table))
        end
      end

      cross_self_references(organization)
      # A row the app hard-deletes leaves its versions behind.
      create(:customer_applied_tax).destroy!
      organization.logo.attach(io: StringIO.new("logo"), filename: "logo.png", content_type: "image/png")
      Invoice.where(organization:).order(:created_at).first.file
        .attach(io: StringIO.new("%PDF"), filename: "invoice.pdf", content_type: "application/pdf")
    end

    # Two rows of each table with self references point at each other, so whichever a batch deletes first is still
    # referenced unless the purge cleared the column.
    def cross_self_references(organization)
      Organizations::Purge::TABLES.each do |table, declaration|
        columns = declaration.fetch(:self_references, [])
        next if columns.empty?

        create(factory_for(table)) while count(table, organization) < 2
        first, second = ActiveRecord::Base.connection.select_values(<<~SQL, "Spec", [organization.id])
          SELECT id FROM #{table} WHERE #{plan.scope(table)} ORDER BY id LIMIT 2
        SQL

        columns.each do |column|
          ActiveRecord::Base.connection.exec_update(<<~SQL, "Spec", [first, second])
            UPDATE #{table} SET #{column} = CASE id WHEN $1 THEN $2 ELSE $1 END WHERE id IN ($1, $2)
          SQL
        end
      end
    end

    def factory_for(table)
      models = Organizations::Purge::Plan.models.select { it.table_name == table }
      names = FactoryBot.factories.select { models.include?(it.build_class) }.map(&:name)
      raise "#{table} has no factory" if names.empty?

      names.min_by { [(it.to_s == table.singularize) ? 0 : 1, it.to_s] }
    end

    def insert_billing_segment(organization)
      card = create(:contract_rate_card, organization:)
      rate = create(:rate_card_rate, organization:, rate_card: card.rate_card)
      binds = [organization.id, card.contract_id, card.contract.customer_id, card.id, rate.id]

      ActiveRecord::Base.connection.exec_insert(<<~SQL, "Spec", binds)
        INSERT INTO billing_segments (organization_id, contract_id, customer_id, contract_rate_card_id, rate_card_rate_id,
          currency, billing_at, started_at, ended_at, cycle_started_at, created_at, updated_at)
        VALUES ($1, $2, $3, $4, $5, 'EUR', now(), now(), now() + interval '1 month', now(), now(), now())
      SQL
    end

    def count(table, organization)
      ActiveRecord::Base.connection.select_value(<<~SQL, "Spec", [organization.id])
        SELECT count(*) FROM #{table} WHERE #{plan.scope(table)}
      SQL
    end

    def counts(organization)
      Organizations::Purge::TABLES.keys.index_with { count(it, organization) }
    end

    def tables_without_rows(organization)
      counts(organization).select { |_, count| count.zero? }.keys
    end

    # The ids of the versions whose snapshot names the organization, of live and deleted rows alike.
    def snapshot_version_ids(organization)
      PaperTrail::Version
        .where("object ->> 'organization_id' = :id OR object_changes -> 'organization_id' ->> 1 = :id", id: organization.id)
        .ids
    end

    # The ids of the versions or attachments of the organization's rows, the organization row included.
    def owned_ids(organization, types_method, model, type_column, id_column)
      [*Organizations::Purge::TABLES.keys, Organizations::Purge::ROOT].flat_map do |table|
        types = plan.public_send(types_method, table)
        next [] if types.empty?

        ids = if table == Organizations::Purge::ROOT
          [organization.id]
        else
          ActiveRecord::Base.connection.select_values(
            "SELECT id FROM #{table} WHERE #{plan.scope(table)}", "Spec", [organization.id]
          )
        end
        model.where(type_column => types, id_column => ids.map(&:to_s)).ids
      end
    end
  end
end
