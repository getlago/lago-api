# frozen_string_literal: true

require "rails_helper"

RSpec.describe Role do
  subject(:role) { build(:role) }

  let_it_be(:organization) { create(:organization) }

  it { expect(described_class).to be_soft_deletable }

  describe "associations" do
    it { is_expected.to belong_to(:organization).optional }
    it { is_expected.to have_many(:membership_roles) }
    it { is_expected.to have_many(:memberships).through(:membership_roles) }
  end

  describe "callbacks" do
    it "normalizes name before validation" do
      role = build(:role, name: "  Some   Role  ")
      role.valid?
      expect(role.name).to eq("Some Role")
    end
  end

  describe "scopes" do
    describe ".with_code" do
      let!(:developer) { create(:role, code: :developer, organization:) }

      before { create(:role, code: :designer, organization:) }

      it "finds role by exact code" do
        expect(described_class.with_code("developer")).to contain_exactly(developer)
      end

      it "returns empty when code does not match" do
        expect(described_class.with_code("nonexistent")).to be_empty
      end
    end

    describe ".with_organization" do
      let_it_be(:other_organization) { create(:organization) }
      let!(:system_role) { create(:role, :admin) }
      let!(:org_role) { create(:role, organization:) }

      before { create(:role, organization: other_organization) }

      it "returns system roles (organization_id is nil) and roles for given organization" do
        result = described_class.with_organization(organization.id)

        expect(result).to contain_exactly(system_role, org_role)
      end

      it "returns only system roles when organization_id is nil" do
        result = described_class.with_organization(nil)

        expect(result).to contain_exactly(system_role)
      end
    end
  end

  describe "validations" do
    context "when role is custom" do
      let(:role) { build(:role, :custom) }

      it { is_expected.to be_valid }

      it "is invalid without code" do
        role.code = nil
        expect(role).not_to be_valid
      end

      it "is invalid with empty code" do
        role.code = ""
        expect(role).not_to be_valid
      end

      it "is invalid with code longer than 100 characters" do
        role.code = "a" * 101
        expect(role).not_to be_valid
      end

      it "is invalid with code containing invalid characters" do
        %w[UPPER Code-with-dash code.with.dot code\ with\ space].each do |code|
          role.code = code
          expect(role).not_to be_valid
          expect(role.errors[:code]).to include("value_is_invalid")
        end
      end

      it "is invalid when code exists in the same organization" do
        create(:role, :custom, code: role.code, organization: role.organization)
        expect(role).not_to be_valid
      end

      it "is valid when code exists in another organization" do
        create(:role, :custom, code: role.code)
        expect(role).to be_valid
      end

      it "is invalid with reserved codes" do
        %w[admin finance manager].each do |code|
          role.code = code
          expect(role).not_to be_valid
        end
      end

      it "is invalid with a reserved name, whatever the case" do
        ["admin", "Admin", "ADMIN", "finance", "Finance", "manager", "Manager", "Admin\u00A0", "Admin\u200B", "Admin\u034F", "Ad\u200Bmin", "\u00A0Finance"].each do |name|
          role.name = name
          expect(role).not_to be_valid
          expect(role.errors[:name]).to include("value_already_exist")
        end
      end

      context "with an existing role already named like a reserved one" do
        let(:existing) { create(:role, :custom) }

        before { existing.update_column(:name, "Admin") } # rubocop:disable Rails/SkipsModelValidations

        it "stays valid when updated without renaming" do
          existing.description = "updated"
          expect(existing).to be_valid
        end
      end

      context "with an existing role whose name holds a Unicode space" do
        let(:existing) { create(:role, :custom) }

        before { existing.update_column(:name, "Admin\u00A0") } # rubocop:disable Rails/SkipsModelValidations

        it "stays valid and keeps its name when updated without renaming" do
          existing.description = "updated"
          expect(existing).to be_valid
          expect(existing.name).to eq("Admin\u00A0")
        end
      end

      it "is invalid without name" do
        role.name = nil
        expect(role).not_to be_valid
      end

      it "is invalid with empty name" do
        role.name = ""
        expect(role).not_to be_valid
      end

      it "is invalid with name longer than 100 characters" do
        role.name = "a" * 101
        expect(role).not_to be_valid
      end

      it "is invalid with description longer than 255 characters" do
        role.description = "a" * 256
        expect(role).not_to be_valid
      end

      it "is invalid with empty permissions" do
        role.permissions = []
        expect(role).not_to be_valid
      end
    end
  end

  describe "database constraints" do
    it "rejects empty name" do
      expect {
        described_class.connection.execute(<<~SQL)
          INSERT INTO roles (id, code, name, permissions, created_at, updated_at)
          VALUES ('#{SecureRandom.uuid}', 'test_code', '', ARRAY['test:view']::text[], now(), now())
        SQL
      }.to raise_error(ActiveRecord::StatementInvalid)
    end

    it "rejects admin with permissions" do
      expect {
        described_class.connection.execute(<<~SQL)
          INSERT INTO roles (id, code, name, admin, permissions, created_at, updated_at)
          VALUES ('#{SecureRandom.uuid}', 'super_admin', 'SuperAdmin', true, ARRAY['test:view']::text[], now(), now())
        SQL
      }.to raise_error(ActiveRecord::StatementInvalid)
    end

    it "rejects predefined roles with permissions" do
      expect {
        described_class.connection.execute(<<~SQL)
          INSERT INTO roles (id, code, name, permissions, created_at, updated_at)
          VALUES ('#{SecureRandom.uuid}', 'accountant', 'Accountant', ARRAY['test:view']::text[], now(), now())
        SQL
      }.to raise_error(ActiveRecord::StatementInvalid)
    end

    it "rejects custom roles without permissions" do
      expect {
        described_class.connection.execute(<<~SQL)
          INSERT INTO roles (id, code, name, organization_id, permissions, created_at, updated_at)
          VALUES ('#{SecureRandom.uuid}', 'accountant', 'Accountant', '#{organization.id}', '{}'::text[], now(), now())
        SQL
      }.to raise_error(ActiveRecord::StatementInvalid)
    end

    it "rejects permissions containing empty strings" do
      expect {
        described_class.connection.execute(<<~SQL)
          INSERT INTO roles (id, code, name, organization_id, permissions, created_at, updated_at)
          VALUES ('#{SecureRandom.uuid}', 'bad_role', 'BadRole', '#{organization.id}', ARRAY['test:view', '']::text[], now(), now())
        SQL
      }.to raise_error(ActiveRecord::StatementInvalid)
    end

    it "rejects permission starting with colon" do
      expect {
        described_class.connection.execute(<<~SQL)
          INSERT INTO roles (id, code, name, organization_id, permissions, created_at, updated_at)
          VALUES ('#{SecureRandom.uuid}', 'bad_role', 'BadRole', '#{organization.id}', ARRAY[':view']::text[], now(), now())
        SQL
      }.to raise_error(ActiveRecord::StatementInvalid)
    end

    it "rejects permission ending with colon" do
      expect {
        described_class.connection.execute(<<~SQL)
          INSERT INTO roles (id, code, name, organization_id, permissions, created_at, updated_at)
          VALUES ('#{SecureRandom.uuid}', 'bad_role', 'BadRole', '#{organization.id}', ARRAY['test:']::text[], now(), now())
        SQL
      }.to raise_error(ActiveRecord::StatementInvalid)
    end

    it "rejects permission with double colon" do
      expect {
        described_class.connection.execute(<<~SQL)
          INSERT INTO roles (id, code, name, organization_id, permissions, created_at, updated_at)
          VALUES ('#{SecureRandom.uuid}', 'bad_role', 'BadRole', '#{organization.id}', ARRAY['test::view']::text[], now(), now())
        SQL
      }.to raise_error(ActiveRecord::StatementInvalid)
    end

    it "allows only one active admin role" do
      described_class.connection.execute(<<~SQL)
        INSERT INTO roles (id, code, name, admin, permissions, created_at, updated_at)
        VALUES ('#{SecureRandom.uuid}', 'first_admin', 'FirstAdmin', true, ARRAY[]::text[], now(), now())
      SQL

      expect {
        described_class.connection.execute(<<~SQL)
          INSERT INTO roles (id, code, name, admin, permissions, created_at, updated_at)
          VALUES ('#{SecureRandom.uuid}', 'second_admin', 'SecondAdmin', true, ARRAY[]::text[], now(), now())
        SQL
      }.to raise_error(ActiveRecord::StatementInvalid)
    end

    it "rejects duplicate codes within same organization" do
      role = create(:role, code: "developer")

      expect {
        described_class.connection.execute(<<~SQL)
          INSERT INTO roles (id, code, name, organization_id, permissions, created_at, updated_at)
          VALUES ('#{SecureRandom.uuid}', 'developer', 'Another Developer', '#{role.organization_id}', ARRAY['test:view']::text[], now(), now())
        SQL
      }.to raise_error(ActiveRecord::StatementInvalid)
    end

    it "prevents modification of predefined role" do
      admin_id = SecureRandom.uuid
      described_class.connection.execute(<<~SQL)
        INSERT INTO roles (id, code, name, admin, permissions, created_at, updated_at)
        VALUES ('#{admin_id}', 'predefined_admin', 'PredefinedAdmin', true, ARRAY[]::text[], now(), now())
      SQL

      expect {
        described_class.connection.execute(<<~SQL)
          UPDATE roles SET description = 'Modified' WHERE id = '#{admin_id}'
        SQL
      }.to raise_error(ActiveRecord::StatementInvalid)
    end

    it "prevents moving custom role to another organization" do
      role = create(:role, :custom, organization:)
      other_organization = create(:organization)

      expect {
        described_class.connection.execute(<<~SQL)
          UPDATE roles SET organization_id = '#{other_organization.id}' WHERE id = '#{role.id}'
        SQL
      }.to raise_error(ActiveRecord::StatementInvalid)
    end

    it "deduplicates permissions" do
      role = create(:role, :custom, organization:, permissions: %w[b:action a:action])

      described_class.connection.execute(<<~SQL)
        UPDATE roles SET permissions = ARRAY['z:action', 'a:action', 'z:action']::text[] WHERE id = '#{role.id}'
      SQL

      role.reload
      expect(role.permissions).to eq(%w[a:action z:action])
    end
  end

  describe "#permissions_hash" do
    subject(:permissions_hash) { role.permissions_hash }

    let(:role) { build(:role, :custom, name:, permissions: %w[addons:view]) }
    let(:name) { "admin" }

    context "when a custom role is named after the admin role" do
      it "grants only the role's explicit permissions" do
        expect(permissions_hash.select { |_, granted| granted }.keys).to eq(%w[addons:view])
      end
    end

    context "when a custom role is named after the finance role" do
      let(:name) { "finance" }

      it "does not inherit the finance permissions" do
        expect(permissions_hash["billing_entities:create"]).to be(false)
      end
    end

    context "with the predefined admin role" do
      let(:role) { create(:role, :admin) }

      it "grants every permission" do
        expect(permissions_hash.values).to all(be(true))
      end

      it "grants the SCIM permissions" do
        expect(permissions_hash.slice("scim:view", "scim:update")).to eq("scim:view" => true, "scim:update" => true)
      end
    end

    %i[finance manager].each do |code|
      context "with the predefined #{code} role" do
        let(:role) { create(:role, code) }

        it "does not grant the SCIM permissions" do
          expect(permissions_hash.slice("scim:view", "scim:update")).to eq("scim:view" => false, "scim:update" => false)
        end
      end
    end

    context "with the predefined finance role" do
      let(:role) { create(:role, :finance) }

      it "resolves the permissions from the role code" do
        expect(permissions_hash["addons:view"]).to be(true)
      end

      it "grants read access to products, rate cards, and contracts without write access" do
        expect(permissions_hash.slice("products:view", "rate_cards:view", "contracts:view")).to eq(
          "products:view" => true,
          "rate_cards:view" => true,
          "contracts:view" => true
        )
        expect(permissions_hash.slice("contracts:create", "contracts:update", "contracts:terminate")).to eq(
          "contracts:create" => false,
          "contracts:update" => false,
          "contracts:terminate" => false
        )
      end

      it "grants read access to plans while keeping writes admin-only" do
        expect(permissions_hash.slice("plans:view")).to eq("plans:view" => true)

        permissions = permissions_hash.slice(
          "products:create", "products:update", "products:delete",
          "rate_cards:create", "rate_cards:update", "rate_cards:delete",
          "plans:create", "plans:update", "plans:delete"
        )

        expect(permissions).to eq(
          "products:create" => false,
          "products:update" => false,
          "products:delete" => false,
          "rate_cards:create" => false,
          "rate_cards:update" => false,
          "rate_cards:delete" => false,
          "plans:create" => false,
          "plans:update" => false,
          "plans:delete" => false
        )
      end

      it "keeps unrelated finance permissions" do
        expect(permissions_hash.slice("billing_entities:create", "analytics:view")).to eq(
          "billing_entities:create" => true,
          "analytics:view" => true
        )
      end
    end

    context "with the predefined manager role" do
      let(:role) { create(:role, :manager) }

      it "grants product, rate card, contract, and plan read access with contract writes" do
        expect(permissions_hash.slice("products:view", "rate_cards:view", "contracts:view", "contracts:create", "contracts:update", "contracts:terminate", "plans:view")).to eq(
          "products:view" => true,
          "rate_cards:view" => true,
          "contracts:view" => true,
          "contracts:create" => true,
          "contracts:update" => true,
          "contracts:terminate" => true,
          "plans:view" => true
        )
      end

      it "keeps product catalog writes and plan writes admin-only" do
        permissions = permissions_hash.slice(
          "products:create", "products:update", "products:delete",
          "rate_cards:create", "rate_cards:update", "rate_cards:delete",
          "plans:create", "plans:update", "plans:delete"
        )

        expect(permissions).to eq(
          "products:create" => false,
          "products:update" => false,
          "products:delete" => false,
          "rate_cards:create" => false,
          "rate_cards:update" => false,
          "rate_cards:delete" => false,
          "plans:create" => false,
          "plans:update" => false,
          "plans:delete" => false
        )
      end

      it "keeps unrelated manager permissions" do
        expect(permissions_hash.slice("payment_receipts:send", "subscriptions:create")).to eq(
          "payment_receipts:send" => true,
          "subscriptions:create" => true
        )
      end
    end
  end
end
