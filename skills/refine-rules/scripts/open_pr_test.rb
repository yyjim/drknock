require "minitest/autorun"
require "stringio"
require "tmpdir"
require_relative "open_pr"

class OpenPRTest < Minitest::Test
  DATE = Date.new(2026, 11, 10)
  GIT_IDENTITY = { "GIT_AUTHOR_NAME" => "t", "GIT_AUTHOR_EMAIL" => "t@x",
                   "GIT_COMMITTER_NAME" => "t", "GIT_COMMITTER_EMAIL" => "t@x" }.freeze

  def setup
    @root = Dir.mktmpdir
    @origin = File.join(@root, "origin.git")
    @repo = File.join(@root, "repo")
    @edits = File.join(@root, "edits")
    @gh_log = File.join(@root, "gh.log")
    GIT_IDENTITY.each { |key, value| ENV[key] = value }
    git(@root, "init", "-q", "--bare", "-b", "main", @origin)
    git(@root, "clone", "-q", @origin, @repo)
    File.write(File.join(@repo, "REVIEW.md"), "# Review\n")
    git(@repo, "add", "REVIEW.md")
    git(@repo, "commit", "-q", "-m", "init")
    git(@repo, "push", "-q", "origin", "main")
    install_fake_gh
    FileUtils.mkdir_p(File.join(@edits, ".agents/rules"))
    File.write(File.join(@edits, ".agents/rules/style.md"), "- **Rule** (P3): Report X.\n")
  end

  def teardown
    ENV["PATH"] = @path
    ENV.delete("FAKE_GH_FAIL")
    ENV.delete("GITHUB_STEP_SUMMARY")
    GIT_IDENTITY.each_key { |key| ENV.delete(key) }
    FileUtils.rm_rf(@root)
  end

  def git(dir, *args)
    out, err, status = Open3.capture3("git", *args, chdir: dir)
    raise err unless status.success?

    out
  end

  def install_fake_gh
    bin = File.join(@root, "bin")
    FileUtils.mkdir_p(bin)
    File.write(File.join(bin, "gh"), <<~SH)
      #!/bin/sh
      echo "$*" >> #{@gh_log}
      if [ "$1 $2" = "pr create" ]; then
        [ -n "$FAKE_GH_FAIL" ] && { echo "boom" >&2; exit 1; }
        echo "https://github.com/o/r/pull/1"
      fi
    SH
    FileUtils.chmod(0o755, File.join(bin, "gh"))
    @path = ENV["PATH"]
    ENV["PATH"] = "#{bin}:#{@path}"
  end

  def open_pr
    Dir.chdir(@repo) do
      OpenPR.open_pr(ref: "origin/main", dir: @edits, title: "docs: refine review rules", body: "Rules", date: DATE)
    end
  end

  def test_pushes_a_branch_with_the_files_and_opens_a_pr
    result = open_pr

    assert_equal "refine-rules/2026-11-10", result["branch"]
    assert_equal "https://github.com/o/r/pull/1", result["url"]
    assert_equal "- **Rule** (P3): Report X.\n", git(@repo, "show", "origin/refine-rules/2026-11-10:.agents/rules/style.md")
    assert_includes File.read(@gh_log), "pr create --base main --head refine-rules/2026-11-10 --label refine-rules"
    assert_equal 1, git(@repo, "worktree", "list").lines.length
  end

  def test_adds_a_suffix_when_the_branch_exists
    git(@repo, "branch", "refine-rules/2026-11-10")

    assert_equal "refine-rules/2026-11-10-2", open_pr["branch"]
  end

  def test_deletes_the_branches_when_the_pr_fails
    ENV["FAKE_GH_FAIL"] = "1"

    assert_raises(RuntimeError) { open_pr }
    assert_empty git(@repo, "ls-remote", "--heads", "origin", "refine-rules/*")
    assert_empty git(@repo, "branch", "--list", "refine-rules/*")
    assert_equal 1, git(@repo, "worktree", "list").lines.length
  end

  def test_fails_when_the_files_make_no_change
    FileUtils.rm_rf(File.join(@edits, ".agents"))
    FileUtils.cp(File.join(@repo, "REVIEW.md"), File.join(@edits, "REVIEW.md"))

    error = assert_raises(RuntimeError) { open_pr }
    assert_match(/make no change/, error.message)
    assert_empty git(@repo, "branch", "--list", "refine-rules/*")
  end

  DECISIONS = {
    "changes" => [
      { "action" => "add", "name" => "Vague names", "file" => "readability.md", "prs" => [128, 120, 38],
        "sources" => ["https://github.com/o/r/pull/128#r1", "https://github.com/o/r/pull/128#r9", "https://github.com/o/r/pull/120#r2",
                      "https://github.com/o/r/pull/38#r3"] },
      { "action" => "add", "name" => "Duplicate keys", "file" => "swift.md", "text" => "Report duplicate keys.\nThey crash.",
        "prs" => [27], "sources" => ["https://github.com/o/r/pull/27#r4"] },
      { "action" => "remove", "name" => "Force unwrap", "file" => "swift.md", "reason" => "Humans rejected it.",
        "prs" => [10, 13200], "sources" => ["https://github.com/o/r/pull/10#r5"] },
      { "action" => "update", "name" => "Names", "file" => "readability.md", "reason" => "Joins Names and Clear names." }
    ],
    "skipped" => [{ "name" => "Stream names", "reason" => "1 PR only" }],
    "most_discussed" => [{ "number" => 128, "url" => "https://github.com/o/r/pull/128", "human_comments" => 14 }],
    "stats" => { "PRs read" => 38, "candidates" => 12 }
  }.freeze

  def test_body_lists_added_and_changed_rules_with_markers
    text = OpenPR.body(DECISIONS)

    assert_includes text, "## Rules added\n\n<!-- refine-rules: add | readability.md | Vague names -->\n" \
                          "- **Vague names** (`readability.md`), 3 PRs: [#128](https://github.com/o/r/pull/128#r1), " \
                          "[#120](https://github.com/o/r/pull/120#r2)\n"
    assert_includes text, "- **Duplicate keys** (`swift.md`), 1 PR: [#27]"
    assert_includes text, "## Rules changed\n\n<!-- refine-rules: remove | swift.md | Force unwrap -->\n" \
                          "- Remove **Force unwrap** (`swift.md`). Humans rejected it. 2 PRs: [#10]"
    assert_includes text, "- Update **Names** (`readability.md`). Joins Names and Clear names.\n"
    assert_includes text, "## Most discussed PRs\n\n- [#128](https://github.com/o/r/pull/128): 14 human comments"
    assert_includes text, "## Stats\n\nPRs read: 38, candidates: 12"
    refute_includes text, "Stream names"
    refute_includes text, "> Report duplicate keys."
    assert text.end_with?("\n")
    assert_includes OpenPR.body(DECISIONS, show_text: true),
                    "1 PR: [#27](https://github.com/o/r/pull/27#r4)\n  > Report duplicate keys.\n  > They crash."
  end

  def test_only_additions
    refute OpenPR.only_additions?(DECISIONS)
    assert OpenPR.only_additions?({ "changes" => [DECISIONS["changes"].first] })
  end

  def test_body_rejects_an_unknown_action
    error = assert_raises(RuntimeError) { OpenPR.body({ "changes" => [{ "action" => "rename" }] }) }
    assert_match(/unknown action: rename/, error.message)
  end

  def test_body_needs_a_change
    error = assert_raises(RuntimeError) { OpenPR.body({ "changes" => [] }) }
    assert_match(/no change to make/, error.message)
  end

  def test_dry_run_prints_the_body_and_writes_skipped_rules_to_the_job_summary
    decisions = File.join(@root, "decisions.json")
    File.write(decisions, JSON.generate(DECISIONS))
    ENV["GITHUB_STEP_SUMMARY"] = File.join(@root, "summary.md")
    out = StringIO.new

    assert_equal 0, OpenPR.run(["--decisions", decisions, "--dry-run"], out: out)
    assert_includes JSON.parse(out.string)["body"], "## Rules added"
    summary = File.read(ENV["GITHUB_STEP_SUMMARY"])
    assert_match(/\A# Refine rules \(dry run\)\n\n## Rules added/, summary)
    assert_includes summary, "## Skipped\n\n- **Stream names**: 1 PR only"
    assert_empty git(@repo, "branch", "--list", "refine-rules/*")
  end

  def test_reports_missing_arguments_as_json
    out = StringIO.new

    assert_equal 1, OpenPR.run(["--decisions", "d.json"], out: out)
    assert_equal "error", JSON.parse(out.string)["status"]
  end

  def test_cost_adds_a_cost_line_to_the_open_pr
    execution = File.join(@root, "execution.json")
    File.write(execution, JSON.generate([{ "type" => "result", "total_cost_usd" => 3.2, "duration_ms" => 600_000, "duration_api_ms" => 300_000,
                                           "modelUsage" => { "claude-opus-5-5" => { "costUSD" => 2.0 }, "claude-sonnet-5-5" => { "costUSD" => 1.2 } } }]))
    File.write(File.join(@root, "bin", "gh"), <<~SH)
      #!/bin/sh
      echo "$*" >> #{@gh_log}
      [ "$1 $2" = "pr list" ] && echo '[{"number":7,"body":"## Rules added"}]'
      exit 0
    SH
    out = StringIO.new

    assert_equal 0, OpenPR.run(["--cost", execution], out: out)
    result = JSON.parse(out.string)
    assert_equal 7, result["pr"]
    assert_includes result["line"], "claude-sonnet-5-5 $1.20"
    assert_includes File.read(@gh_log), "pr edit 7 --body ## Rules added\n\n## Cost\n\n"
  end
end
