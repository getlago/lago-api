# frozen_string_literal: true

RSpec.describe Scenarist::Matching do
  subject(:matching) { described_class.new(config) }

  let(:config) { Sample.build }

  def project(actual, expected)
    matching.project(actual, expected)
  end

  # [a value that matches, the expected value, a value that does not match, what the failure shows for it]
  {
    "a partial hash" => [{"a" => 1, "b" => 2}, {"a" => 1}, {"a" => 2, "b" => 3}, {"a" => 2}],
    "a list in order" => [[1, 2], [1, 2], [2, 1], [2, 1]],
    "~unordered" => [[1, 2], {"~unordered" => [2, 1]}, [1, 3], [1, 3]],
    "~exact" => [{"a" => 1}, {"~exact" => {"a" => 1}}, {"a" => 1, "b" => 2}, {"a" => 1, "b" => 2}],
    "exact in a nested hash" => [
      {"a" => {"b" => 1}}, {"~exact" => {"a" => {"b" => 1}}},
      {"a" => {"b" => 1, "c" => 2}}, {"a" => {"b" => 1, "c" => 2}}
    ],
    "unordered inside exact" => [
      {"v" => [{"a" => 1}]}, {"~exact" => {"v" => {"~unordered" => [{"a" => 1}]}}},
      {"v" => [{"a" => 1, "b" => 2}]}, {"v" => [{"a" => 1, "b" => 2}]}
    ],
    "an empty hash inside exact" => [{"m" => {}}, {"~exact" => {"m" => {}}}, {"m" => {"x" => 1}}, {"m" => {"x" => 1}}],
    "~not" => ["active", {"~not" => "pending"}, "pending", "pending"],
    "~format" => ["2026-01-01", {"~format" => "date"}, "2026-01-01T00:00:00Z", "2026-01-01T00:00:00Z"],
    "~time" => ["2026-01-01T00:00:00Z", {"~time" => "2026-01-01T00:00:00.000000Z"}, "2026-01-01T00:00:01Z", "2026-01-01T00:00:01Z"],
    "~decimal" => ["1550.0", {"~decimal" => 1550}, "1550.5", "1550.5"],
    "~json" => ['{"a": 1, "b": 2}', {"~json" => {"a" => 1}}, '{"a": 2}', {"a" => 2}],
    "~length" => [[1, 2], {"~length" => 2}, [1], {"~length" => 1}],
    "~length with ~match" => [
      [{"a" => 1, "b" => 2}], {"~length" => 1, "~match" => [{"a" => 1}]},
      [{"a" => 2}], {"~length" => 1, "~match" => [{"a" => 2}]}
    ],
    "~length with a ~match that fails on length" => [
      [1, 2], {"~match" => {"~unordered" => [2, 1]}, "~length" => 2},
      [2, 1, 1], {"~length" => 3, "~match" => [2, 1, 1]}
    ],
    "a plain key named like a matcher" => [{"format" => "pdf"}, {"format" => "pdf"}, {"format" => "csv"}, {"format" => "csv"}],
    "the matcher of an extension" => [3, {"~between" => [1, 5]}, 9, 9],
    "the matcher of an extension inside exact" => [
      {"n" => 3}, {"~exact" => {"n" => {"~between" => [1, 5]}}}, {"n" => 9}, {"n" => 9}
    ]
  }.each do |matcher, (matching_value, expected, other, projected)|
    it "matches #{matcher}" do
      expect(project(matching_value, expected)).to eq(expected)
      expect(project(other, expected)).to eq(projected)
    end
  end

  it "marks a missing key" do
    expect(project({"a" => 1}, {"b" => nil})).to eq({"b" => "<missing>"})
    expect(project({"a" => 1}, {"~exact" => {"a" => 1, "b" => nil}})).to eq({"a" => 1, "b" => "<missing>"})
  end

  it "compares a time to the second" do
    expect(project("2026-01-01T00:00:00.900000Z", {"~time" => "2026-01-01T00:00:00Z"})).to eq({"~time" => "2026-01-01T00:00:00Z"})
  end

  describe "#validate" do
    def errors(expected)
      [].tap { |messages| matching.validate(expected, ->(message) { messages << message }) }
    end

    it "accepts registered matchers, nested ones included" do
      expect(errors({"a" => [{"~exact" => {"b" => {"~length" => 1, "~match" => [{"~between" => [1, 2]}]}}}]})).to be_empty
    end

    it "refuses an unknown matcher, a matcher next to other keys and what a matcher refuses" do
      names = "~unordered, ~exact, ~not, ~format, ~time, ~decimal, ~json, ~length, ~match, ~between"

      expect(errors({"~exat" => 1})).to eq(["`~exat` must be one of #{names}, alone in its hash (`~match` goes with `~length`)"])
      expect(errors({"~not" => 1, "code" => 2}).first).to start_with("`~not` must be one of")
      expect(errors({"~match" => [1]}).first).to start_with("`~match` must be one of")
      expect(errors({"~length" => -1})).to eq(["`~length` takes a number of items, 0 or more"])
      expect(errors({"~format" => "other"})).to eq(["unknown format `other`, one of uuid, timestamp, timestamp_usec, date"])
      expect(errors({"~unordered" => 1})).to eq(["`~unordered` takes a list"])
      expect(errors({"~between" => 1})).to eq(["`~between` takes two numbers"])
    end
  end
end
