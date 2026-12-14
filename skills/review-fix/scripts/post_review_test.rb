require "minitest/autorun"
require "open3"
require "stringio"
require "tmpdir"
require_relative "post_review"

class PostReviewTest < Minitest::Test
  class FakeClient
    attr_reader :posted, :superseded, :deleted, :diff_lines

    def initialize(review_ids: [], foreign_ids: [], threads: [], diff_lines: nil, reject_inline: false, reject_delete: false)
      @diff_lines = diff_lines
      @review_ids = review_ids + foreign_ids
      @foreign_ids = foreign_ids
      @threads = threads
      @reject_inline = reject_inline
      @reject_delete = reject_delete
      @posted = []
      @superseded = []
      @deleted = []
    end

    def head_commit
      "abc123"
    end

    def dry_run?
      false
    end

    def review_ids_to_supersede
      @review_ids
    end

    def review_threads
      @threads
    end

    def delete_thread(thread)
      raise "gh api -X DELETE failed: Not Found" if @reject_delete

      @deleted << thread["id"]
    end

    def supersede(id)
      return false if @foreign_ids.include?(id)

      @superseded << id
      true
    end

    def post_review(payload)
      raise "gh api failed: 422" if @reject_inline && payload[:comments].any?

      @posted << payload
    end
  end

  def finding(severity, path: "A.swift", line: 3)
    { "path" => path, "line" => line, "severity" => severity, "body" => "Problem." }
  end

  def thread(id, *bodies, resolved: false, outdated: false)
    { "id" => id, "isResolved" => resolved, "isOutdated" => outdated, "path" => "A.swift", "line" => 3,
      "comments" => { "nodes" => bodies.map { |body| { "body" => body } } } }
  end

  def own_comment(title = "Old problem.")
    PostReview.comment_body("severity" => "P1", "body" => title)
  end

  def comment(severity, color)
    "#{badge(severity, color)}  **Problem.**\n\n#{PostReview::FINDING_MARKER}"
  end

  def badge(severity, color)
    "<sub><sub>![#{severity} Badge](https://img.shields.io/badge/#{severity}-#{color}?style=flat)</sub></sub>"
  end

  def counts(*values)
    values.zip(%w[red yellow green]).each_with_index.map { |(count, color), i| "![P#{i + 1}: #{count}](https://img.shields.io/badge/P#{i + 1}-#{count}-gray?labelColor=#{color}&style=flat)" }.join(" ")
  end

  def run_review(findings, client, decisions: [], log: StringIO.new)
    PostReview.run(findings, decisions: decisions, client: client, commit: "abc123", log: log)
  end

  def decision(id, value, reason = "Reason.")
    { "id" => id, "decision" => value, "reason" => reason }
  end

  def test_no_findings_posts_lgtm
    client = FakeClient.new
    run_review([], client)

    body = client.posted.first[:body]
    assert body.start_with?("## ✅ LGTM\n\nNo issues found.")
    assert_empty client.posted.first[:comments]
  end

  def test_only_p2_p3_is_lgtm_with_inline_comments
    client = FakeClient.new
    run_review([finding("P2"), finding("P3", line: 9)], client)

    payload = client.posted.first
    assert_includes payload[:body], "No blocking issues.\n\n#{counts(0, 1, 1)}\n"
    assert_equal [comment("P2", "yellow"), comment("P3", "green")], payload[:comments].map { |c| c[:body] }
    assert_equal "abc123", payload[:commit_id]
  end

  def test_supersedes_own_reviews_and_skips_foreign
    client = FakeClient.new(review_ids: [1, 2], foreign_ids: [3])
    run_review([finding("P1")], client)

    assert_equal [1, 2], client.superseded
  end

  def test_rejected_inline_comments_fall_back_to_body
    client = FakeClient.new(reject_inline: true)
    run_review([finding("P1", path: "B.swift", line: 40)], client)

    payload = client.posted.first
    assert_empty payload[:comments]
    assert_includes payload[:body], "- `B.swift:40` #{badge('P1', 'red')}  **Problem.**"
  end

  def test_findings_outside_the_diff_go_to_the_body_and_the_rest_stay_inline
    client = FakeClient.new(diff_lines: { "A.swift" => Set[3] })
    log = StringIO.new
    result = run_review([finding("P3"), finding("P3", path: "B.yml", line: 537)], client, log: log)

    payload = client.posted.first
    assert_equal [["A.swift", 3]], payload[:comments].map { |c| [c[:path], c[:line]] }
    assert payload[:body].end_with?("#{PostReview::REVIEW_MARKER}\n\n- `B.yml:537` #{comment('P3', 'green')}")
    assert_includes log.string, "Listed B.yml:537 in the review body: outside the diff"
    assert_equal 1, result[:outside_diff]
  end

  DIFF = <<~DIFF
    diff --git a/A.swift b/A.swift
    index 1..2 100644
    --- a/A.swift
    +++ b/A.swift
    @@ -10,4 +10,4 @@ struct A {
     let a = 1
    -let b = 2
    +let b = 3
    +++ counter
    \\ No newline at end of file
    @@ -40 +40,0 @@
    -removed
    diff --git a/Gone.swift b/Gone.swift
    deleted file mode 100644
    --- a/Gone.swift
    +++ /dev/null
    @@ -1 +0,0 @@
    -gone
    diff --git a/New.swift b/New.swift
    --- /dev/null
    +++ b/New.swift
    @@ -0,0 +1,2 @@
    +one
    +two
  DIFF

  def test_diff_lines_lists_the_new_side_lines_of_each_hunk
    assert_equal({ "A.swift" => Set[10, 11, 12], "New.swift" => Set[1, 2] }, PostReview.diff_lines(DIFF))
  end

  def test_comment_body_adds_the_badge_and_the_type_emoji
    body = PostReview.comment_body("severity" => "P1", "body" => "issue: Crash.\n\nEmpty list -> crash.\n\n**Fix:** Use `prefix`.")

    assert_equal "#{badge('P1', 'red')}  **🐛 Crash.**\n\nEmpty list -> crash.\n\n**Fix:** Use `prefix`.\n\n#{PostReview::FINDING_MARKER}", body
  end

  def test_reported_blocking_finding_still_blocks_lgtm
    client = FakeClient.new
    run_review([finding("P1").merge("reported" => true), finding("P3", line: 9)], client)

    payload = client.posted.first
    assert_equal "Found 1 blocking issue.\n\n#{counts(1, 0, 1)}\n\n#{PostReview::REVIEW_MARKER}", payload[:body]
    assert_equal [9], payload[:comments].map { |c| c[:line] }
  end

  def test_deletes_only_threads_decided_close
    threads = [
      thread("fixed", own_comment),
      thread("kept", own_comment),
      thread("replied", own_comment, "Not a bug, see the caller."),
      thread("resolved", own_comment, resolved: true),
      thread("codex", "Codex finding.")
    ]
    client = FakeClient.new(threads: threads)
    log = StringIO.new
    decisions = [decision("fixed", "close", "The code now clamps the limit."), decision("kept", "keep"), decision("replied", "close")]
    run_review([finding("P1").merge("thread_id" => "kept")], client, decisions: decisions, log: log)

    assert_equal ["fixed"], client.deleted
    assert_empty client.posted.first[:comments]
    assert_includes client.posted.first[:body], "Found 1 blocking issue."
    assert_includes log.string, "Deleted thread fixed (A.swift:3): The code now clamps the limit."
    assert_includes log.string, "Kept thread replied (A.swift:3): it has a reply"
  end

  def test_deletes_outdated_threads_and_posts_their_findings_again
    threads = [thread("outdated", own_comment, outdated: true), thread("outdated-replied", own_comment, "Why?", outdated: true)]
    client = FakeClient.new(threads: threads)
    run_review([finding("P2").merge("thread_id" => "outdated")], client, decisions: [decision("outdated", "keep")])

    assert_equal ["outdated"], client.deleted
    assert_equal [3], client.posted.first[:comments].map { |c| c[:line] }
  end

  def test_missing_decision_posts_deletes_and_supersedes_nothing
    client = FakeClient.new(review_ids: [1], threads: [thread("fixed", own_comment), thread("forgotten", own_comment)])
    log = StringIO.new
    result = run_review([finding("P2")], client, decisions: [decision("fixed", "close")], log: log)

    assert_equal "missing_decisions", result[:status]
    assert_equal ["forgotten"], result[:missing]
    assert_empty client.posted
    assert_empty client.deleted
    assert_empty client.superseded
    assert_includes result[:message], "No decision for threads: forgotten. Nothing posted."
  end

  def test_load_input_rejects_an_unknown_decision
    error = assert_raises(RuntimeError) { PostReview.load_input(JSON.generate("threads" => [decision("T1", "delete")])) }
    assert_includes error.message, "decision delete"
  end

  def test_current_threads_skips_outdated_and_resolved
    threads = [thread("open", own_comment), thread("outdated", own_comment, outdated: true), thread("done", own_comment, resolved: true)]

    assert_equal ["open"], PostReview.current_threads(threads).map { |t| t["id"] }
  end

  def test_failed_delete_keeps_the_finding_on_its_thread
    client = FakeClient.new(threads: [thread("outdated", own_comment, outdated: true)], reject_delete: true)
    log = StringIO.new
    result = run_review([finding("P2").merge("thread_id" => "outdated")], client, decisions: [decision("outdated", "keep")], log: log)

    assert_includes log.string, "Could not delete thread outdated: gh api -X DELETE failed"
    assert_empty client.posted.first[:comments]
    assert_empty result[:deleted]
  end

  def test_finding_on_a_resolved_thread_is_posted_again
    client = FakeClient.new(threads: [thread("done", own_comment, "Fixed.", resolved: true)])
    log = StringIO.new
    run_review([finding("P1").merge("thread_id" => "done")], client, log: log)

    assert_equal 1, client.posted.first[:comments].length
    assert_includes log.string, "Posted A.swift:3 again: thread done is not an open thread of an earlier run"
  end

  def test_failed_post_supersedes_no_review
    client = FakeClient.new(review_ids: [1])
    client.define_singleton_method(:post_review) { |_payload| raise "gh api failed: 502" }

    assert_raises(RuntimeError) { run_review([], client) }
    assert_empty client.superseded
  end

  def test_github_client_deletes_each_comment_of_a_thread
    client = PostReview::GitHubClient.new(repo: "acme/app", pr: 12)
    calls = []
    client.define_singleton_method(:run) { |*command, **| calls << command.join(" ") }
    client.delete_thread("comments" => { "nodes" => [{ "databaseId" => 7 }, { "databaseId" => 8 }] })

    assert_equal ["gh api -X DELETE repos/acme/app/pulls/comments/7", "gh api -X DELETE repos/acme/app/pulls/comments/8"], calls
  end

  def test_superseded_review_matches_marker_and_legacy_lgtm
    assert PostReview.superseded_review?("body" => "Found 1 blocking issue.\n\n#{PostReview::REVIEW_MARKER}")
    assert PostReview.superseded_review?("body" => "## ✅ LGTM\n\nClaude reviewed this PR.")
    refute PostReview.superseded_review?("body" => PostReview::SUPERSEDED_BODY)
    refute PostReview.superseded_review?("body" => "Approved with some comments")
  end

  def test_moved_pr_head_posts_and_deletes_nothing
    client = FakeClient.new(review_ids: [1], threads: [thread("fixed", own_comment)])
    log = StringIO.new
    posted = PostReview.run([finding("P1")], decisions: [decision("fixed", "close")], client: client, commit: "old999", log: log)

    assert_equal "stale", posted[:status]
    assert_empty client.posted
    assert_empty client.superseded
    assert_empty client.deleted
    assert_includes posted[:message], "The PR head is abc123, but the review is of old999."
  end

  def test_load_input_rejects_missing_keys
    error = assert_raises(RuntimeError) { PostReview.load_input('{"findings": [{"path": "A.swift"}]}') }
    assert_includes error.message, "line, severity, body"
  end

  def test_dry_run_appends_step_summary
    Dir.mktmpdir do |dir|
      summary_path = File.join(dir, "summary.md")
      File.write(summary_path, "existing\n")
      client = PostReview::DryRunClient.new(reader: FakeClient.new, out: StringIO.new, summary_path: summary_path)
      run_review([finding("P2", path: "C.swift", line: 5)], client)

      summary = File.read(summary_path)
      assert summary.start_with?("existing\n## AI review (dry run)")
      assert_includes summary, "No blocking issues.\n\n#{counts(0, 1, 0)}\n"
      assert_includes summary, "#### `C.swift:5`\n\n#{badge('P2', 'yellow')}  **Problem.**"
    end
  end

  DEFAULT_REVIEWS = [{ "id" => 9, "body" => "## ✅ LGTM" }, { "id" => 10, "body" => "Looks fine." }].freeze

  def run_cli(*args, threads: [], pr_author: "alice", pr_data: :default, errors: nil, reviews: DEFAULT_REVIEWS, local_head: "def456", input: nil, execution: nil)
    Dir.mktmpdir do |dir|
      calls = File.join(dir, "calls.log")
      threads_file = File.join(dir, "threads.json")
      reviews_file = File.join(dir, "reviews.json")
      File.write(threads_file, JSON.generate({ "data" => { "repository" => { "pullRequest" => pr_data == :default ? { "author" => { "login" => pr_author }, "reviewThreads" => { "nodes" => threads } } : pr_data } }, "errors" => errors }.compact))
      File.write(reviews_file, JSON.generate([reviews]))
      File.write(File.join(dir, "gh"), <<~SH)
        #!/bin/sh
        echo "gh $*" >> "#{calls}"
        case "$*" in
          "repo view"*) echo acme/app ;;
          "pr diff"*) printf 'diff --git a/A.swift b/A.swift\n+++ b/A.swift\n@@ -1 +3 @@\n+x\n' ;;
          *graphql*) cat "#{threads_file}" ;;
          *headRefOid*) echo def456 ;;
          *) cat "#{reviews_file}" ;;
        esac
      SH
      File.write(File.join(dir, "git"), "#!/bin/sh\necho #{local_head}\n")
      File.chmod(0o755, File.join(dir, "gh"), File.join(dir, "git"))
      input_path = File.join(dir, "input.json")
      File.write(input_path, JSON.generate(input)) if input
      execution_path = File.join(dir, "execution.json")
      File.write(execution_path, JSON.generate(execution)) if execution

      env = { "PATH" => "#{dir}:#{ENV.fetch('PATH')}", "GITHUB_STEP_SUMMARY" => nil }
      args = args.map { |arg| { input: input_path, execution: execution_path }.fetch(arg, arg) }
      stdout, stderr, status = Open3.capture3(env, "ruby", File.join(__dir__, "post_review.rb"), *args, chdir: dir)
      return [JSON.parse(stdout.lines.last), stderr, status.exitstatus, File.read(calls)]
    end
  end

  def test_cli_threads_lists_current_own_threads
    result, _stderr, code, = run_cli("threads", "--pr", "12", threads: [thread("T1", own_comment("Off by one.")), thread("T2", "Codex.")])

    assert_equal 0, code
    assert_equal "ok", result["status"]
    assert_equal [["T1", "P1", "Off by one."]], result["threads"].map { |t| [t["id"], t["severity"], t["title"]] }
  end

  def test_answered_threads_include_resolved_and_outdated_threads_with_a_reply
    threads = [thread("resolved", own_comment, "Intentional.", resolved: true), thread("outdated", own_comment, "No.", outdated: true),
               thread("silent", own_comment, resolved: true), thread("foreign", "Codex.", "Fixed.")]

    assert_equal %w[resolved outdated], PostReview.answered_threads(threads).map { |t| t["id"] }
  end

  def test_cli_threads_lists_answered_threads_with_every_reply
    answered = thread("T1", own_comment("English string."), "Intentional: English-only experiment.", "Thanks.", resolved: true)
    answered["originalLine"] = 270
    answered["comments"]["nodes"][1].merge!("author" => { "login" => "alice" }, "authorAssociation" => "CONTRIBUTOR")
    result, _stderr, code, = run_cli("threads", "--pr", "12", threads: [answered])

    assert_equal 0, code
    assert_empty result["threads"]
    summary = result["answered"].first
    assert_equal ["T1", "English string.", true, 270], summary.values_at("id", "title", "resolved", "original_line")
    assert_equal [["alice", true, "Intentional: English-only experiment."], [nil, false, "Thanks."]],
                 summary["replies"].map { |reply| reply.values_at("author", "counts", "body") }
  end

  def test_answered_summary_keeps_outdated_lines_deleted_users_and_long_replies
    outdated = thread("T1", own_comment, "x" * 3000, outdated: true)
    outdated.merge!("line" => nil, "originalLine" => 270)
    outdated["comments"]["nodes"].last.merge!("author" => nil, "authorAssociation" => "NONE")
    summary = PostReview.answered_summary(outdated, pr_author: nil)

    assert_equal [nil, 270, true], summary.values_at(:line, :original_line, :outdated)
    reply = summary[:replies].first
    assert_equal [nil, false], reply.values_at(:author, :counts)
    assert_equal "#{'x' * PostReview::REPLY_LIMIT}…", reply[:body]
  end

  def test_trusted_reply_needs_the_pr_author_or_a_trusted_association
    reply = ->(login, association) { { "author" => login && { "login" => login }, "authorAssociation" => association } }

    assert PostReview.trusted_reply?(reply.call("alice", "CONTRIBUTOR"), "alice")
    assert PostReview.trusted_reply?(reply.call("bob", "COLLABORATOR"), "alice")
    refute PostReview.trusted_reply?(reply.call("eve", "CONTRIBUTOR"), "alice")
    refute PostReview.trusted_reply?(reply.call(nil, "NONE"), nil)
  end

  def test_cli_threads_fails_with_the_github_error_when_there_is_no_pull_request
    result, _stderr, code, = run_cli("threads", "--pr", "12", pr_data: nil, errors: [{ "message" => "Resource not accessible by integration" }])

    assert_equal 2, code
    assert_includes result["message"], "no data for PR 12 in acme/app. Resource not accessible by integration"
  end

  def test_cli_threads_refuses_a_working_tree_that_is_not_the_pr_head
    result, _stderr, code, = run_cli("threads", "--pr", "12", local_head: "other1")

    assert_equal 2, code
    assert_equal "error", result["status"]
    assert_includes result["message"], "is not the head of PR 12 in acme/app"
  end

  def test_cli_dry_run_post_reads_only_and_reports_the_result
    input = { "findings" => [finding("P2")], "threads" => [decision("T1", "keep")] }
    result, stderr, code, calls = run_cli("post", "--pr", "12", "--input", :input, "--dry-run", threads: [thread("T1", own_comment)], input: input)

    assert_equal 0, code
    assert_equal({ "status" => "posted", "review" => "lgtm", "dry_run" => true, "new_comments" => 1, "outside_diff" => 0, "kept" => ["T1"], "deleted" => [] }, result)
    assert_includes stderr, "[dry run] Superseded review 9"
    assert_includes stderr, '"commit_id": "def456"'
    assert_includes calls, "repos/acme/app/pulls/12/reviews"
    assert_includes calls, "owner=acme -f repo=app"
    refute_match(/PUT|DELETE|mutation|--input/, calls)
  end

  def test_cli_post_exits_1_when_a_decision_is_missing
    result, _stderr, code, = run_cli("post", "--pr", "12", "--input", :input, threads: [thread("T1", own_comment)],
                                     input: { "findings" => [], "threads" => [] })

    assert_equal 1, code
    assert_equal({ "status" => "missing_decisions", "missing" => ["T1"] }, result.slice("status", "missing"))
  end

  def test_cli_reports_bad_input_as_an_error
    result, _stderr, code, = run_cli("post", "--pr", "12", "--input", :input, input: { "findings" => [finding("P0")] })

    assert_equal 2, code
    assert_includes result["message"], "severity P0"
  end

  def execution_result(models = { "claude-sonnet-5-5" => 0.2040968 })
    { "type" => "result", "total_cost_usd" => models.values.sum, "duration_ms" => 64_935, "duration_api_ms" => 55_247,
      "modelUsage" => models.transform_values { |cost| { "costUSD" => cost } } }
  end

  def test_cost_line_shows_cost_model_and_duration
    assert_equal "🍬 $0.20 · 🛫 claude-sonnet-5-5 · ⏳ 55s/1m5s #{PostReview::COST_MARKER}",
                 PostReview.cost_line(execution_result)
  end

  def test_cost_line_splits_the_cost_by_model
    line = PostReview.cost_line(execution_result("claude-opus-5-5" => 1.5, "claude-haiku-5-5" => 0.05))

    assert_includes line, "☕ $1.55 · 🚀 claude-opus-5-5 $1.50 · 🛵 claude-haiku-5-5 $0.05 · ⏳"
  end

  def test_cost_emoji_grows_with_the_cost
    assert_equal %w[🍬 ☕ 🍔 🔥💸], [0.1, 0.5, 9.99, 300].map { |amount| PostReview.cost_emoji(amount) }
  end

  def test_cost_target_is_the_newest_own_review_of_the_commit_without_a_cost
    marker = PostReview::REVIEW_MARKER
    reviews = [
      { "id" => 1, "commit_id" => "def456", "body" => "Done. #{marker}" },
      { "id" => 2, "commit_id" => "def456", "body" => "Done. #{marker}\n#{PostReview::COST_MARKER}" },
      { "id" => 3, "commit_id" => "old111", "body" => "Done. #{marker}" },
      { "id" => 4, "commit_id" => "def456", "body" => "Codex review." }
    ]

    assert_equal 1, PostReview.cost_target(reviews, "def456")["id"]
    assert_nil PostReview.cost_target(reviews, "new999")
  end

  def test_cli_cost_appends_the_cost_to_the_review_of_this_run
    reviews = [{ "id" => 11, "commit_id" => "def456", "body" => "## ✅ LGTM\n\n#{PostReview::REVIEW_MARKER}" }]
    result, _stderr, code, calls = run_cli("cost", "--pr", "12", "--execution-file", :execution,
                                           reviews: reviews, execution: [execution_result])

    assert_equal 0, code
    assert_equal({ "status" => "posted", "review_id" => 11 }, result.slice("status", "review_id"))
    assert_includes calls, "-X PUT repos/acme/app/pulls/12/reviews/11 -f body=## ✅ LGTM"
  end

  def test_cli_cost_dry_run_updates_no_review
    result, _stderr, code, calls = run_cli("cost", "--pr", "12", "--execution-file", :execution, "--dry-run",
                                           execution: [execution_result])

    assert_equal 0, code
    assert_equal "summary", result["status"]
    refute_match(/PUT/, calls)
  end

  def test_rejects_a_bad_repo
    error = assert_raises(RuntimeError) { PostReview::GitHubClient.new(repo: "https://github.com/acme/app", pr: 1) }
    assert_includes error.message, "OWNER/NAME"
  end

  def test_exit_record_accepts_a_known_status
    assert_equal({ status: "error", message: "No access." }, PostReview.exit_record("error", " No access. "))
  end

  def test_exit_record_rejects_an_unknown_status
    assert_raises(RuntimeError) { PostReview.exit_record("failed", "") }
  end

  def test_cli_exit_writes_the_file
    Dir.mktmpdir do |dir|
      file = File.join(dir, "exit.json")
      out, status = Open3.capture2("ruby", File.join(__dir__, "post_review.rb"), "exit", "--file", file,
                                   "--status", "error", "--message", "code-review failed.")

      assert status.success?, out
      assert_equal({ "status" => "error", "message" => "code-review failed." }, JSON.parse(File.read(file)))
    end
  end

  def test_cli_exit_rejects_an_unknown_status
    out, status = Open3.capture2("ruby", File.join(__dir__, "post_review.rb"), "exit", "--file", "/dev/null", "--status", "failed")

    refute status.success?
    assert_equal "error", JSON.parse(out)["status"]
  end

  def test_read_exit_reads_a_known_status
    Dir.mktmpdir do |dir|
      file = File.join(dir, "exit.json")
      File.write(file, '{"status":"done","message":" Posted 2 findings. "}')

      assert_equal({ status: "done", message: "Posted 2 findings." }, PostReview.read_exit(file))
    end
  end

  def test_read_exit_treats_a_missing_or_bad_file_as_error
    Dir.mktmpdir do |dir|
      bad = File.join(dir, "bad.json")
      File.write(bad, "not json")
      unknown = File.join(dir, "unknown.json")
      File.write(unknown, '{"status":"failed"}')

      [File.join(dir, "missing.json"), bad, unknown].each do |file|
        assert_equal({ status: "error", message: PostReview::NO_EXIT_MESSAGE }, PostReview.read_exit(file))
      end
    end
  end

  def test_check_exit_posts_a_comment_on_error
    Dir.mktmpdir do |dir|
      file = File.join(dir, "exit.json")
      File.write(file, '{"status":"error","message":"Push rejected."}')
      summary = File.join(dir, "summary.md")
      posted = []

      record = PostReview.check_exit(file: file, name: "ai-fix", run_url: "https://run", dry_run: false,
                                     summary_path: summary, post: ->(body) { posted << body })

      assert_equal "error", record[:status]
      assert_equal ["⚠️ **ai-fix failed.** Push rejected. [Open the run](https://run)"], posted
      assert_equal "ai-fix exit: error. Push rejected.\n", File.read(summary)
    end
  end

  def test_check_exit_posts_nothing_on_done_or_dry_run
    Dir.mktmpdir do |dir|
      done = File.join(dir, "done.json")
      File.write(done, '{"status":"done","message":"Fixed."}')
      posted = []
      post = ->(body) { posted << body }

      PostReview.check_exit(file: done, name: "ai-fix", run_url: "u", dry_run: false, summary_path: nil, post: post)
      PostReview.check_exit(file: File.join(dir, "missing.json"), name: "ai-fix", run_url: "u", dry_run: true,
                            summary_path: nil, post: post)

      assert_empty posted
    end
  end

  def test_cli_check_exit_fails_the_step_on_error
    Dir.mktmpdir do |dir|
      out, status = Open3.capture2({ "GITHUB_REPOSITORY" => "acme/app" }, "ruby", File.join(__dir__, "post_review.rb"),
                                   "check-exit", "--file", File.join(dir, "missing.json"), "--pr", "1",
                                   "--name", "AI review", "--dry-run")

      assert_equal 1, status.exitstatus
      assert_equal "error", JSON.parse(out)["status"]
    end
  end
end
