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

  context "with a production whose sandbox still exists" do
    let(:organization) { create(:organization, :with_sandbox) }

    before { customer }

    it "refuses to purge it, and deletes nothing" do
      expect(result.error).to be_a(BaseService::ForbiddenFailure)
      expect(result.error.code).to eq("sandbox_not_purged")
      expect(Customer.exists?(customer.id)).to be(true)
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
      attachment_ids = owned_ids(organization, :attachment_types, ActiveStorage::Attachment, :record_type, :record_id)
      blobs = ActiveStorage::Attachment.where(id: attachment_ids).map(&:blob)
      other_version_ids = owned_ids(other_organization, :version_types, PaperTrail::Version, :item_type, :item_id)
      other_attachment_ids = owned_ids(other_organization, :attachment_types, ActiveStorage::Attachment, :record_type, :record_id)
      other_counts = counts(other_organization)

      expect(version_ids).not_to be_empty
      expect(attachment_ids.size).to eq(2) # the invoice file and the organization logo

      expect { result }.to have_enqueued_job(ActiveStorage::PurgeJob).exactly(blobs.size).times
      blobs.each { expect(ActiveStorage::PurgeJob).to have_been_enqueued.with(it) }

      expect(result.finished).to be(true)
      expect(counts(organization).values.uniq).to eq([0])
      expect(Organization.exists?(organization.id)).to be(false)
      expect(PaperTrail::Version.where(id: version_ids)).to be_empty
      expect(ActiveStorage::Attachment.where(id: attachment_ids)).to be_empty

      expect(counts(other_organization)).to eq(other_counts)
      expect(Organization.exists?(other_organization.id)).to be(true)
      expect(PaperTrail::Version.where(id: other_version_ids).count).to eq(other_version_ids.size)
      expect(ActiveStorage::Attachment.where(id: other_attachment_ids).count).to eq(2)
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
