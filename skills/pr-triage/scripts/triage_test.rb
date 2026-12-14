require "minitest/autorun"
require "open3"
require "tmpdir"
require_relative "triage"

class PrTriageTest < Minitest::Test
  SCRIPT = File.expand_path("triage.rb", __dir__)

  def file(name, lines = 10, deletions: 0, status: "modified")
    { "filename" => name, "status" => status, "additions" => lines, "deletions" => deletions }
  end

  def measure(files, draft: false, title: "Fix save")
    PrTriage.measure(repo: "o/r", pr: 1, pull: pull(draft, title), files: files, triage_md: nil)
  end

  def pull(draft = false, title = "Fix save")
    { "title" => title, "body" => "Fixes a crash.", "head" => "abc123", "draft" => draft, "base" => "main" }
  end

  def judgment(source: [], tests: [], **fields)
    { "source" => source, "tests" => tests, "mechanical_spread" => false, "door" => "two_way",
      "door_reason" => "A bug fix.", "blast_radius" => "narrow", "blast_area" => nil, "blast_reason" => "A settings screen.",
      "confidence" => "high" }.merge(fields.transform_keys(&:to_s))
  end

  def triage(files, **judgment_fields)
    PrTriage.combine(measure(files), judgment(**judgment_fields))
  end

  def sources(count, lines)
    (1..count).map { |i| file("a#{i}.rb", lines) }
  end

  def size(files, **fields)
    triage(files, source: files.map { |f| f["filename"] }, **fields)["size"]
  end

  def test_size_boundaries
    assert_equal "S", size(sources(1, 99))
    assert_equal "M", size(sources(1, 100))
    assert_equal "M", size(sources(1, 799))
    assert_equal "L", size(sources(1, 800))
  end

  def test_ten_files_with_ten_added_lines_are_large_before_the_line_rule
    assert_equal "L", size(sources(10, 10))
    assert_equal "M", size(sources(9, 50))
  end

  def test_files_with_fewer_than_ten_added_lines_do_not_count_toward_the_file_limit
    assert_equal "S", size(sources(30, 3))
    assert_equal "M", size(sources(9, 20) + (1..20).map { |i| file("b#{i}.rb", 9) })
  end

  def test_only_source_added_lines_count
    result = triage([file("a.rb", 50), file("README.md", 5000)], source: ["a.rb"])
    assert_equal "S", result["size"]
    assert_equal 50, result["source_added_lines"]
    assert_equal 1, result["source_files"]
  end

  def test_deleted_lines_do_not_count
    result = triage([file("a.rb", 50, deletions: 2000)], source: ["a.rb"])
    assert_equal "S", result["size"]
    assert_equal "safe", result["label"]
  end

  def test_deleted_source_files_do_not_count
    files = sources(2, 30) + (1..10).map { |i| file("old#{i}.rb", 0, deletions: 300, status: "removed") }
    result = triage(files, source: files.map { |f| f["filename"] })
    assert_equal "S", result["size"]
    assert_equal 2, result["source_files"]
  end

  def test_no_source_or_tests_is_xs
    assert_equal "XS", triage([file("README.md", 900)])["size"]
  end

  def test_tests_only_change_is_s
    assert_equal "S", triage([file("FooTests.swift", 900)], tests: ["FooTests.swift"])["size"]
  end

  def test_xs_keeps_the_judged_door
    result = triage([file("App/App.entitlements")], door: "one_way", door_reason: "Adds an app group.")
    assert_equal "XS", result["size"]
    assert_equal "one_way", result["door"]
    assert_equal "risky", result["label"]
  end

  def test_mechanical_spread_is_s
    assert_equal "S", size(sources(20, 50), mechanical_spread: true)
    assert_equal "XS", triage([file("README.md")], mechanical_spread: true)["size"]
  end

  def test_safe_pr
    result = triage(sources(1, 300), source: ["a1.rb"])
    assert_equal "M", result["size"]
    assert_equal "safe", result["label"]
    assert_empty result["reasons"]
    assert_equal "narrow", result["blast_radius"]
    assert_nil result["blast_area"]
    assert_equal "A settings screen.", result["blast_reason"]
    refute result.key?("product_decision")
  end

  def test_medium_confidence_is_safe
    assert_equal "safe", triage([file("a.rb")], source: ["a.rb"], confidence: "medium")["label"]
  end

  def test_one_way_door_is_risky
    result = triage([file("a.rb")], source: ["a.rb"], door: "one_way", door_reason: "Renames a Codable key.")
    assert_equal "risky", result["label"]
    assert_equal ["One-way door: Renames a Codable key."], result["reasons"]
  end

  def test_wide_blast_radius_is_risky
    result = triage([file("a.rb")], source: ["a.rb"], blast_radius: "wide", blast_area: "purchase",
                                    blast_reason: "Changes the paywall.")
    assert_equal "risky", result["label"]
    assert_equal ["Wide blast radius (purchase): Changes the paywall."], result["reasons"]
  end

  def test_check_causes
    assert_equal "check", size_label(sources(10, 10))
    assert_equal "check", triage([file("a.rb")], source: ["a.rb"], confidence: "low")["label"]
    assert_equal "check", triage([file("TRIAGE.md")])["label"]
  end

  def size_label(files)
    triage(files, source: files.map { |f| f["filename"] })["label"]
  end

  def test_highest_label_wins_and_all_reasons_are_listed
    files = sources(10, 10) + [file("TRIAGE.md")]
    result = triage(files, source: files.first(10).map { |f| f["filename"] }, door: "one_way",
                           door_reason: "Drops a column.", blast_radius: "wide", blast_area: "save", blast_reason: "Changes save.",
                           confidence: "low")
    assert_equal "risky", result["label"]
    assert_equal ["One-way door: Drops a column.", "Wide blast radius (save): Changes save.", "The size is L.",
                  "The judgment has low confidence.", "The PR changes TRIAGE.md."],
                 result["reasons"]
  end

  def test_draft_is_skipped_without_a_label
    result = PrTriage.combine(measure([file("a.rb")], draft: true), {})
    assert_equal "The PR is a draft.", result["skipped"]
    refute result.key?("label")
  end

  def test_umbrella_and_merge_prs_are_skipped_without_a_label
    { "feat: onboarding umbrella" => "The PR is an umbrella PR.", "[Umbrella] Design Assistant" => "The PR is an umbrella PR.",
      "Merge release/2.3 into main" => "The PR merges a branch.", "merge develop to release" => "The PR merges a branch.",
      "Merge branch 'main' into release/2.3" => "The PR merges a branch.",
      "Merge branch 'release-1.2' into main" => "The PR merges a branch.",
      "Merge release-1.2 into main" => "The PR merges a branch.",
      "Merge branch hotfix-login into main" => "The PR merges a branch." }.each do |title, reason|
      result = PrTriage.combine(measure([file("a.rb")], title: title), {})
      assert_equal reason, result["skipped"], title
      refute result.key?("label")
    end
  end

  def test_a_merge_feature_title_is_not_skipped
    refute measure([file("a.rb")], title: "feat: merge two documents").key?("skipped")
    refute measure([file("a.rb")], title: "Merge layers in the editor").key?("skipped")
    refute measure([file("a.rb")], title: "Merge main-thread image decoding fix").key?("skipped")
    refute measure([file("a.rb")], title: "Merge development flags into one config").key?("skipped")
    ["Merge 'Releases' tab into Settings", "Merge branch 'developer-tools' into feature",
     "Merge branch mainline-fix into feat"].each do |title|
      refute measure([file("a.rb")], title: title).key?("skipped"), title
    end
  end

  def test_renaming_triage_md_is_check
    renamed = file("docs/TRIAGE.md", 0).merge("previous_filename" => "TRIAGE.md", "status" => "renamed")
    assert_includes triage([renamed])["reasons"], "The PR changes TRIAGE.md."
  end

  def test_bad_judgment_is_check
    files = [file("a.rb", 300)]
    [nil, {}, judgment(source: ["b.rb"]), judgment.merge("tests" => nil), judgment(door: "unknown"),
     judgment(door_reason: " "), judgment(blast_radius: "high"), judgment(blast_reason: ""),
     judgment(blast_radius: "wide", blast_area: nil),
     judgment(mechanical_spread: "no"), judgment(confidence: "none")].each do |bad|
      result = PrTriage.combine(measure(files), bad)
      assert_nil result["size"]
      assert_equal "unknown", result["door"]
      assert_equal "check", result["label"]
      assert_match(/\ATriage failed: /, result["reasons"].first)
    end
  end

  def test_empty_judgment_says_it_is_missing
    assert_equal ["Triage failed: The judgment is missing."], PrTriage.combine(measure([file("a.rb")]), {})["reasons"]
  end

  def test_measure_error_is_check
    result = PrTriage.combine({ "error" => "gh api failed: HTTP 404" }, judgment)
    assert_equal "check", result["label"]
    assert_equal ["Triage failed: gh api failed: HTTP 404"], result["reasons"]
  end

  def test_diff_from_files_uses_each_patch
    diff = PrTriage.diff_from_files([{ "filename" => "a.rb", "patch" => "@@ -1 +1 @@\n-a\n+b" },
                                     { "filename" => "logo.png" }])
    assert_equal "--- a.rb\n@@ -1 +1 @@\n-a\n+b\n--- logo.png\n(no patch: binary or too large)\n", diff
  end

  def test_diff_from_files_without_a_patch_fails
    error = assert_raises(RuntimeError) { PrTriage.diff_from_files([{ "filename" => "logo.png" }]) }
    assert_match "No diff is available", error.message
  end

  def patched(name, patch)
    file(name).merge("patch" => patch)
  end

  def outputs(pr_diff:, draft: false)
    PrTriage.outputs(repo: "o/r", pr: 1, pull: pull(draft), triage_md: "One-way: DocumentSchema/.", pr_diff: pr_diff,
                     files: [patched("a.rb", "@@ -1 +1 @@\n-a\n+b"), file("logo.png")])
  end

  def test_outputs_keep_patches_out_of_measure
    result, diff = outputs(pr_diff: "diff --git a/a.rb b/a.rb\n")
    assert_equal ["repo", "pr", "title", "body", "head", "draft", "triage_md_changed", "triage_md", "files"], result.keys
    assert_equal "One-way: DocumentSchema/.", result["triage_md"]
    assert_equal [{ "filename" => "a.rb", "status" => "modified", "additions" => 10, "deletions" => 0 },
                  { "filename" => "logo.png", "status" => "modified", "additions" => 10, "deletions" => 0 }],
                 result["files"]
    assert_equal "diff --git a/a.rb b/a.rb\n", diff
  end

  def test_outputs_build_the_diff_from_patches_when_gh_pr_diff_fails
    _, diff = outputs(pr_diff: nil)
    assert_equal "--- a.rb\n@@ -1 +1 @@\n-a\n+b\n--- logo.png\n(no patch: binary or too large)\n", diff
  end

  def test_outputs_of_a_skipped_pr_have_no_diff
    result, diff = outputs(pr_diff: nil, draft: true)
    assert_equal "The PR is a draft.", result["skipped"]
    assert_nil diff
  end

  def test_write_puts_both_files_in_the_folder_and_removes_an_old_diff
    Dir.mktmpdir do |dir|
      out = File.join(dir, "run")
      paths = PrTriage.write(out, measure([file("a.rb")]), "the diff")
      assert_equal "the diff", File.read(paths["diff"])
      assert_equal 1, JSON.parse(File.read(paths["measure"]))["pr"]

      paths = PrTriage.write(out, { "error" => "gh failed" }, nil)
      assert_nil paths["diff"]
      refute File.exist?(File.join(out, "diff.patch"))
      assert_equal({ "error" => "gh failed" }, JSON.parse(File.read(paths["measure"])))
    end
  end

  def run_result(measure_json, judgment_json)
    Dir.mktmpdir do |dir|
      paths = { "measure" => measure_json, "judgment" => judgment_json }.map do |name, text|
        File.join(dir, "#{name}.json").tap { |path| File.write(path, text) }
      end
      stdout, status = Open3.capture2("ruby", SCRIPT, "result", "--measure", paths[0], "--judgment", paths[1])
      assert status.success?
      JSON.parse(stdout)
    end
  end

  def test_result_command_combines_the_files
    result = run_result(JSON.generate(measure([file("a.rb")])), JSON.generate(judgment(source: ["a.rb"])))
    assert_equal "S", result["size"]
    assert_equal "safe", result["label"]
  end

  def test_result_command_with_unreadable_judgment_is_check
    result = run_result(JSON.generate(measure([file("a.rb")])), "{not json")
    assert_equal "check", result["label"]
    assert_match "Cannot read", result["reasons"].first
  end

  def test_result_command_writes_the_out_file
    Dir.mktmpdir do |dir|
      paths = [JSON.generate(measure([file("a.rb")])), JSON.generate(judgment(source: ["a.rb"]))]
              .each_with_index.map { |text, i| File.join(dir, "#{i}.json").tap { |path| File.write(path, text) } }
      out = File.join(dir, "result.json")
      stdout, status = Open3.capture2("ruby", SCRIPT, "result", "--measure", paths[0], "--judgment", paths[1],
                                      "--out", out)
      assert status.success?
      assert_equal JSON.parse(stdout), JSON.parse(File.read(out))
    end
  end

  class FakeGh
    attr_reader :calls

    def initialize(labels, comments: [], user: "me", head_sha: "fff9999aaa", fail_on: nil)
      @labels = labels
      @comments = comments
      @user = user
      @head_sha = head_sha
      @fail_on = fail_on
      @calls = []
    end

    def call(args)
      @calls << args
      raise "gh api failed: HTTP 403" if @fail_on && args.include?(@fail_on)

      return "#{@user}\n" if args[1] == "user"
      return "#{@head_sha}\n" if args[1] == "repos/o/r/pulls/7"
      return @comments.map { |id, login| "#{id}\t#{login}\n" }.join if args.any? { |arg| arg.end_with?("/comments") }

      args.include?("--paginate") ? @labels.map { |name| "#{name}\n" }.join : ""
    end

    def writes
      calls.select { |args| args.include?("-X") }
    end

    def comment_write
      writes.find { |args| args.any? { |arg| arg.include?("comments") } }
    end
  end

  def risky_result
    triage([file("a.rb", 120)], source: ["a.rb"], door: "one_way", door_reason: "Changes | the schema.",
                                blast_radius: "wide", blast_area: "save and load", blast_reason: "Save.")
  end

  def publish(result, gh, dry_run: false, step_summary: nil, author: "me")
    PrTriage.publish(result, repo: "o/r", pr: 7, head_sha: "abc1234def", dry_run: dry_run, step_summary: step_summary,
                             author: author, gh: gh)
  end

  def test_check_title_and_summary
    result = risky_result
    assert_equal "risky · one-way · blast radius: save and load · size M", PrTriage.check_title(result)
    summary = PrTriage.check_summary(result)
    refute_match "One-way door", summary
    refute_match "Label", summary
    assert_match "| Door | one-way | Changes \\| the schema. |", summary
    assert_match "| Size | M: 120 added source lines in 1 files |", summary
  end

  def test_check_summary_is_only_the_table
    result = PrTriage.combine(measure([file("a.rb", 900)]),
                              judgment(source: ["a.rb"], confidence: "low", blast_radius: "wide", blast_area: "login",
                                       blast_reason: "Sign in."))
    summary = PrTriage.check_summary(result)
    assert summary.start_with?("| | Result | Reason |")
    refute_match "| Note |", summary
    ["Wide blast radius", "The size is L", "low confidence"].each { |reason| refute_match reason, summary }
  end

  def test_check_summary_adds_a_note_row_for_reasons_without_a_row
    result = PrTriage.combine(measure([file("a.rb"), file("TRIAGE.md")]), judgment(source: ["a.rb"]))
    assert_match "| Note | check | The PR changes TRIAGE.md. |", PrTriage.check_summary(result)
    assert_match "| Note | check | Triage failed: no result |", PrTriage.check_summary(PrTriage::NO_RESULT)
  end

  def test_check_title_leaves_out_a_narrow_blast_radius
    assert_equal "safe · two-way · size S", PrTriage.check_title(triage([file("a.rb")], source: ["a.rb"]))
  end

  def test_publish_replaces_other_triage_labels_and_creates_a_check_run
    gh = FakeGh.new(["bug", "triage/safe", "triage/accepted"])
    assert_match "Labeled triage/risky", publish(risky_result, gh)
    assert_equal 4, gh.writes.size
    add, delete, check, = gh.writes
    assert_equal "repos/o/r/issues/7/labels/triage%2Fsafe", delete.last
    assert_equal "labels[]=triage/risky", add.last
    assert_includes check, "repos/o/r/check-runs"
    %w[name=pr-triage head_sha=abc1234def status=completed conclusion=neutral].each do |field|
      assert_includes check, field
    end
    assert_includes check, "output[title]=risky · one-way · blast radius: save and load · size M"
  end

  def test_publish_without_a_head_sha_sets_the_label_and_the_comment_but_no_check_run
    gh = FakeGh.new(["triage/safe"])
    assert_equal "Labeled triage/risky and created the triage comment: risky · one-way · blast radius: save and load · size M",
                 PrTriage.publish(risky_result, repo: "o/r", pr: 7, dry_run: false, author: "me", gh: gh)
    assert_empty gh.writes.select { |args| args.include?("repos/o/r/check-runs") }
    assert_equal 3, gh.writes.size
    body = gh.comment_write.last
    assert_match "Triage of `fff9999`", body
    refute_match "check run", body
  end

  def test_publish_keeps_the_correct_label
    gh = FakeGh.new(["triage/risky"])
    publish(risky_result, gh)
    assert_empty gh.writes.select { |args| args.any? { |arg| arg.include?("/labels") } }
  end

  def test_publish_without_a_result_file_is_check
    result = PrTriage.read_result("/no/such/result.json")
    gh = FakeGh.new([])
    publish(result, gh)
    assert_equal "labels[]=triage/check", gh.writes.first.last
    check = gh.writes.find { |args| args.include?("repos/o/r/check-runs") }
    assert_includes check, "output[title]=check · door unknown · size unknown"
    assert_match "Triage failed: no result", check.last
    assert_match "Triage failed: no result", gh.comment_write.last
  end

  def test_publish_creates_the_triage_comment_when_there_is_none
    gh = FakeGh.new([], comments: [[55, "someone"]])
    assert_match "created the triage comment", publish(risky_result, gh)
    assert_equal ["api", "-X", "POST", "repos/o/r/issues/7/comments"], gh.comment_write.first(4)
    body = gh.comment_write.last
    assert body.start_with?("body=<!-- pr-triage -->\n### ![risky](https://img.shields.io/badge/risky-d93f0b) " \
                            "![one-way](https://img.shields.io/badge/one--way-d93f0b) " \
                            "![blast radius: save and load](https://img.shields.io/badge/blast%20radius%3A%20save%20and%20load-d93f0b) " \
                            "![size M](https://img.shields.io/badge/size%20M-0969da)\n\n")
    assert_match "| Door | one-way | Changes \\| the schema. |", body
    assert_match "Triage of `abc1234`", body
    assert_match "check run of each commit", body
  end

  def test_badges_of_a_safe_pr
    assert_equal "![safe](https://img.shields.io/badge/safe-0e8a16) ![two-way](https://img.shields.io/badge/two--way-0969da) " \
                 "![size S](https://img.shields.io/badge/size%20S-218bff)",
                 PrTriage.badges(triage([file("a.rb")], source: ["a.rb"]))
  end

  def test_badges_of_a_failed_and_a_low_confidence_triage
    assert_equal "![check](https://img.shields.io/badge/check-fbca04) ![unknown](https://img.shields.io/badge/unknown-9f9f9f) " \
                 "![size unknown](https://img.shields.io/badge/size%20unknown-9f9f9f)", PrTriage.badges(PrTriage::NO_RESULT)
    assert_match "![low confidence](https://img.shields.io/badge/low%20confidence-fbca04)",
                 PrTriage.badges(triage([file("a.rb")], source: ["a.rb"], confidence: "low"))
  end

  def test_badge_escapes_shields_separators_and_markdown
    assert_equal "![a_b-c x/y](https://img.shields.io/badge/a__b--c%20%5Bx%5D%2Fy-555)", PrTriage.badge("a_b-c [x]/y", "555")
  end

  def test_footer_is_normal_text
    gh = FakeGh.new([])
    publish(risky_result, gh)
    refute_match "<sub>", gh.comment_write.last
  end

  def test_publish_updates_its_own_triage_comment
    gh = FakeGh.new([], comments: [[41, "me"], [42, "me"]])
    assert_match "updated the triage comment", publish(risky_result, gh)
    assert_equal ["api", "-X", "PATCH", "repos/o/r/issues/comments/42"], gh.comment_write.first(4)
  end

  def test_publish_ignores_a_triage_comment_of_another_author
    gh = FakeGh.new([], comments: [[41, "someone"]])
    publish(risky_result, gh)
    assert_includes gh.comment_write, "POST"
  end

  def test_publish_updates_the_comment_of_an_app_author
    gh = FakeGh.new([], comments: [[41, "github-actions[bot]"], [43, "drknock[bot]"]])
    publish(risky_result, gh, author: "drknock[bot]")
    assert_equal "repos/o/r/issues/comments/43", gh.comment_write[3]
  end

  def test_comment_author_is_the_actions_bot_in_github_actions
    gh = FakeGh.new([], user: "jim")
    assert_equal "github-actions[bot]", PrTriage.comment_author(gh, { "GITHUB_ACTIONS" => "true" })
    assert_empty gh.calls
    assert_equal "jim", PrTriage.comment_author(gh, {})
  end

  def test_publish_rejects_a_result_without_a_valid_label
    Dir.mktmpdir do |dir|
      path = File.join(dir, "result.json")
      ['{"label":"great"}', '{"door":"two_way"}', "[]"].each do |bad|
        File.write(path, bad)
        assert_equal PrTriage::NO_RESULT, PrTriage.read_result(path)
      end
    end
  end

  def test_publish_skipped_pr_changes_nothing
    gh = FakeGh.new(["triage/safe"])
    assert_match "The PR is a draft.", publish({ "repo" => "o/r", "pr" => 7, "skipped" => "The PR is a draft." }, gh)
    assert_empty gh.calls
  end

  def test_dry_run_makes_no_github_calls_and_writes_the_step_summary
    gh = FakeGh.new([])
    assert_match "## risky", publish(risky_result, gh, dry_run: true)
    Dir.mktmpdir do |dir|
      path = File.join(dir, "summary.md")
      assert_match "job summary", publish(risky_result, gh, dry_run: true, step_summary: path)
      assert_match "| Blast radius | wide (save and load) | Save. |", File.read(path)
    end
    assert_empty gh.calls
  end

  def test_publish_write_failure_raises
    gh = FakeGh.new([], fail_on: "repos/o/r/check-runs")
    assert_raises(RuntimeError) { publish(risky_result, gh) }
  end

  def test_publish_command_exits_non_zero_when_gh_fails
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "gh"), "#!/bin/sh\necho 'HTTP 403' >&2\nexit 1\n")
      File.chmod(0o755, File.join(dir, "gh"))
      env = { "PATH" => "#{dir}:#{ENV['PATH']}", "GITHUB_STEP_SUMMARY" => nil }
      _, stderr, status = Open3.capture3(env, "ruby", SCRIPT, "publish", "--result", "/no/such.json", "--pr", "7",
                                         "--repo", "o/r", "--head-sha", "abc")
      refute status.success?
      assert_match "Publish failed", stderr
    end
  end
end
