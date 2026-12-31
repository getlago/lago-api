# frozen_string_literal: true

require "rails_helper"

RSpec.describe Scim::ListPagination do
  subject(:result) { instance.list_response(relation) { |group| {displayName: group.display_name} } }

  let(:instance) { dummy_class.new(ActionController::Parameters.new(query)) }
  let(:dummy_class) do
    Class.new do
      include Scim::ListPagination

      attr_reader :params

      public :list_response

      def initialize(params)
        @params = params
      end
    end
  end
  let(:query) { {} }
  let(:organization) { create(:organization) }
  let(:relation) { ScimGroup.where(organization:) }
  let(:group_count) { 20 }
  let(:first_created_at) { Time.utc(2026, 1, 1) }
  let(:names) { result[:Resources].pluck(:displayName) }

  # Inserted from the newest to the oldest, so that the insertion order is not the expected one.
  before do
    rows = (1..group_count).map do |position|
      created_at = first_created_at + position.minutes
      {organization_id: organization.id, display_name: "Group #{position}", created_at:, updated_at: created_at}
    end
    ScimGroup.insert_all!(rows.reverse) # rubocop:disable Rails/SkipsModelValidations
  end

  def group_names(positions)
    positions.map { |position| "Group #{position}" }
  end

  context "with a startIndex that is not a multiple of count" do
    let(:query) { {startIndex: "11", count: "7"} }

    it "returns the records 11 to 17" do
      expect(result).to eq(
        schemas: ["urn:ietf:params:scim:api:messages:2.0:ListResponse"],
        totalResults: 20,
        startIndex: 11,
        itemsPerPage: 7,
        Resources: group_names(11..17).map { |name| {displayName: name} }
      )
    end
  end

  context "when the page is the last one" do
    let(:query) { {startIndex: "20", count: "7"} }

    it "returns the remaining record" do
      expect(result).to include(totalResults: 20, startIndex: 20, itemsPerPage: 1)
      expect(names).to eq(["Group 20"])
    end
  end

  %w[0 -5].each do |start_index|
    context "when startIndex is #{start_index}" do
      let(:query) { {startIndex: start_index, count: "2"} }

      it "starts at the first record" do
        expect(result).to include(totalResults: 20, startIndex: 1, itemsPerPage: 2)
        expect(names).to eq(group_names(1..2))
      end
    end
  end

  context "with more records than the largest page" do
    let(:group_count) { 101 }

    [nil, "1000"].each do |count|
      context "when count is #{count.inspect}" do
        let(:query) { {count:}.compact }

        it "returns 100 records" do
          expect(result).to include(totalResults: 101, startIndex: 1, itemsPerPage: 100)
          expect(names).to eq(group_names(1..100))
        end
      end
    end
  end

  %w[0 -3].each do |count|
    context "when count is #{count}" do
      let(:query) { {count:} }

      it "returns the total without records" do
        expect(result).to include(totalResults: 20, startIndex: 1, itemsPerPage: 0, Resources: [])
      end
    end
  end

  [["abc", "abc"], ["2.5", "2.5"], ["0x10", "0x10"], ["", ""], [["3"], ["3"]], [{a: "3"}, {a: "3"}]].each do |start_index, count|
    context "when startIndex and count are #{start_index.inspect}" do
      let(:query) { {startIndex: start_index, count:} }

      it "uses the defaults" do
        expect(result).to include(totalResults: 20, startIndex: 1, itemsPerPage: 20)
        expect(names).to eq(group_names(1..20))
      end
    end
  end

  context "when startIndex does not fit in a bigint" do
    let(:query) { {startIndex: (10**30).to_s} }

    it "returns an empty page" do
      expect(result).to include(totalResults: 20, startIndex: 10**30, itemsPerPage: 0, Resources: [])
    end
  end

  [{count: "0"}, {startIndex: "21"}].each do |empty_page_query|
    context "when the page is empty with #{empty_page_query}" do
      let(:query) { empty_page_query }
      let(:queries) { [] }

      it "only counts the records" do
        relation
        subscriber = ->(*, payload) { queries << payload[:sql] if payload[:sql].include?("scim_groups") }
        ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") { result }

        expect(result[:Resources]).to eq([])
        expect(queries).to contain_exactly(a_string_including("COUNT(*)"))
      end
    end
  end

  context "when records have the same created_at" do
    before { relation.update_all(created_at: first_created_at, updated_at: first_created_at) } # rubocop:disable Rails/SkipsModelValidations

    it "orders them by id" do
      expect(names).to eq(relation.sort_by(&:id).map(&:display_name))
    end
  end

  context "when the relation has an order" do
    let(:relation) { ScimGroup.where(organization:).order(created_at: :desc) }

    it "replaces it" do
      expect(names).to eq(group_names(1..20))
    end
  end

  context "with records of another organization and discarded records" do
    let(:group_count) { 2 }

    before do
      create(:scim_group)
      create(:scim_group, organization:, deleted_at: Time.current)
    end

    it "does not count or return them" do
      expect(result).to include(totalResults: 2, itemsPerPage: 2)
      expect(names).to eq(group_names(1..2))
    end
  end
end
