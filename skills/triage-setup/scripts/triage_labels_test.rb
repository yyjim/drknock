require "minitest/autorun"
require_relative "triage_labels"

class TriageLabelsTest < Minitest::Test
  class FakeGh
    attr_reader :calls

    def initialize(existing)
      @existing = existing
      @calls = []
    end

    def call(args)
      @calls << args
      args[0, 2] == %w[label list] ? @existing.map { |name| "#{name}\n" }.join : ""
    end
  end

  def test_creates_missing_labels_and_updates_existing_labels
    gh = FakeGh.new(["triage/check", "bug"])
    result = TriageLabels.run("o/r", dry_run: false, gh: gh)
    assert_equal [{ "name" => "triage/safe", "action" => "created" },
                  { "name" => "triage/check", "action" => "updated" },
                  { "name" => "triage/risky", "action" => "created" }], result["labels"]
    creates = gh.calls.drop(1)
    assert_equal 3, creates.size
    assert(creates.all? { |args| args.last == "--force" && args.include?("o/r") })
  end

  def test_create_args_have_the_color_and_description
    args = TriageLabels.create_args("o/r", TriageLabels::LABELS.last)
    assert_equal ["label", "create", "triage/risky", "--repo", "o/r", "--color", "D93F0B", "--description",
                  "AI triage: one-way change or a wide blast radius. Review with care, for example on a device.", "--force"],
                 args
  end

  def test_dry_run_reads_labels_and_changes_nothing
    gh = FakeGh.new(["triage/safe"])
    result = TriageLabels.run("o/r", dry_run: true, gh: gh)
    assert_equal %w[update create create], result["labels"].map { |label| label["action"] }
    assert_equal [%w[label list]], gh.calls.map { |args| args.first(2) }
  end

  def test_gh_failure_raises
    failing = ->(_args) { raise "gh label failed: HTTP 403" }
    error = assert_raises(RuntimeError) { TriageLabels.run("o/r", dry_run: false, gh: failing) }
    assert_match "HTTP 403", error.message
  end
end
