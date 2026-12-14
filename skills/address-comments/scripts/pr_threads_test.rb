require "minitest/autorun"
require "open3"
require "stringio"
require "tmpdir"
require_relative "pr_threads"

class PrThreadsTest < Minitest::Test
  class FakeClient
    attr_reader :replies, :resolved, :comments, :reactions

    def initialize(reject_resolve: false)
      @reject_resolve = reject_resolve
      @replies = []
      @resolved = []
      @comments = []
      @reactions = []
    end

    def react(comment_id)
      @reactions << comment_id
    end

    def reply(thread_id, body)
      @replies << [thread_id, body]
    end

    def resolve(thread_id)
      raise "gh api graphql failed: Resource not accessible by integration" if @reject_resolve

      @resolved << thread_id
    end

    def comment(body)
      @comments << body
    end
  end

  USER = { "login" => "alice", "__typename" => "User" }.freeze
  BOT = { "login" => "coderabbitai", "__typename" => "Bot" }.freeze

  ME = "review-bot[bot]"

  def note(body, author: USER, id: 1, at: "2026-10-30T01:00:00Z", rockets: [])
    { "databaseId" => id, "body" => body, "author" => author, "createdAt" => at, "url" => "https://github.com/o/r/pull/1#discussion_r#{id}",
      "reactions" => { "nodes" => rockets.map { |login, time| { "createdAt" => time, "user" => { "login" => login } } } } }
  end

  def thread(id, *notes, resolved: false)
    { "id" => id, "isResolved" => resolved, "isOutdated" => false, "path" => "A.swift", "line" => 3,
      "comments" => { "nodes" => notes } }
  end

  def reply(thread_id, decision = "fixed", body = "Done.")
    { "thread_id" => thread_id, "decision" => decision, "body" => body }
  end

  def post(replies, threads, client = FakeClient.new, **options)
    PrThreads.post(replies, commit: "abcdef1", verify: {}, client: client, threads: threads, **options)
  end

  def review(author, state, body)
    { "databaseId" => 9, "state" => state, "body" => body, "author" => { "login" => author, "__typename" => "User" } }
  end

  def test_open_threads_skips_resolved_and_answered_threads
    threads = [
      thread("T1", note("Rename this.")),
      thread("T2", note("Old."), resolved: true),
      thread("T3", note("Fix this."), note("Done.\n\n#{PrThreads::REPLY_MARKER}"))
    ]

    assert_equal ["T1"], PrThreads.open_threads(threads).map { |item| item["id"] }
  end

  def test_open_threads_skips_a_thread_with_our_rocket_after_the_last_comment
    threads = [
      thread("T1", note("Fix this.", rockets: [[ME, "2026-10-30T02:00:00Z"]])),
      thread("T2", note("Fix this.", rockets: [["alice", "2026-10-30T02:00:00Z"]]))
    ]

    assert_equal ["T2"], PrThreads.open_threads(threads, viewer: ME).map { |item| item["id"] }
  end

  def test_open_threads_keeps_a_thread_with_a_reply_after_our_rocket
    threads = [thread("T1", note("Fix this.", rockets: [[ME, "2026-10-30T02:00:00Z"]]),
                      note("Still broken.", id: 2, at: "2026-10-30T03:00:00Z"))]

    assert_equal ["T1"], PrThreads.open_threads(threads, viewer: ME).map { |item| item["id"] }
  end

  def test_open_threads_keeps_a_thread_with_a_new_reply_after_ours
    threads = [thread("T1", note("Fix this."), note("Done. #{PrThreads::REPLY_MARKER}"), note("Not yet."))]

    assert_equal ["T1"], PrThreads.open_threads(threads).map { |item| item["id"] }
  end

  def test_open_threads_selects_only_the_thread_of_the_trigger_comment
    threads = [thread("T1", note("A", id: 1)), thread("T2", note("B", id: 2), note("/ai-fix", id: 3))]

    assert_equal ["T2"], PrThreads.open_threads(threads, comment_id: 3).map { |item| item["id"] }
  end

  def test_open_threads_uses_all_threads_for_a_comment_outside_the_threads
    threads = [thread("T1", note("A", id: 1)), thread("T2", note("B", id: 2))]

    assert_equal %w[T1 T2], PrThreads.open_threads(threads, comment_id: 99).map { |item| item["id"] }
  end

  def test_thread_summary_marks_bot_authors
    summary = PrThreads.thread_summary(thread("T1", note("Leak.", author: BOT)))

    assert_equal "coderabbitai", summary[:author]
    assert summary[:bot]
    assert_equal [{ author: "coderabbitai", body: "Leak." }], summary[:comments]
  end

  def test_thread_summary_marks_review_fix_findings_from_a_user_account_as_bot
    summary = PrThreads.thread_summary(thread("T1", note("Leak.\n\n<!-- review-fix-finding -->")))

    assert summary[:bot]
  end

  def test_requested_changes_keeps_the_latest_review_of_each_author
    reviews = [
      review("alice", "CHANGES_REQUESTED", "Split this."),
      review("alice", "APPROVED", ""),
      review("bob", "CHANGES_REQUESTED", "Add tests."),
      review("carol", "COMMENTED", "Nice.")
    ]

    assert_equal ["bob"], PrThreads.requested_changes(reviews).map { |item| item[:author] }
  end

  def test_command_options_remove_the_command
    assert_equal({ instructions: "keep the public API", resolve: false }, PrThreads.command_options("/ai-fix keep the public API"))
    assert_equal({ instructions: "", resolve: false }, PrThreads.command_options("/ai-fix"))
  end

  def test_command_options_read_resolve
    assert_equal({ instructions: "keep the API", resolve: true }, PrThreads.command_options("/ai-fix --resolve keep the API"))
    assert_equal({ instructions: "", resolve: true }, PrThreads.command_options("/ai-fix --resolve"))
  end

  def test_command_options_read_resolve_only_after_the_command
    assert_equal({ instructions: "do not use --resolve", resolve: false }, PrThreads.command_options("/ai-fix do not use --resolve"))
  end

  def test_threads_result_reads_the_options_of_a_thread_reply
    pull_request = { "reviewThreads" => { "nodes" => [thread("T1", note("Leak.", id: 1), note("/ai-fix --resolve", id: 2))] },
                     "reviews" => { "nodes" => [] } }

    result = PrThreads.threads_result(pull_request, comment_id: 2, trigger_body: PrThreads.trigger_body(pull_request.dig("reviewThreads", "nodes"), 2))

    assert result[:resolve]
    assert_equal ["T1"], result[:threads].map { |item| item[:id] }
  end

  def test_threads_result_without_a_trigger_does_not_resolve
    pull_request = { "reviewThreads" => { "nodes" => [] }, "reviews" => { "nodes" => [] } }

    result = PrThreads.threads_result(pull_request)

    assert_equal false, result[:resolve]
    assert_nil result[:instructions]
  end

  def test_load_input_needs_a_commit_for_a_fixed_reply
    error = assert_raises(RuntimeError) { PrThreads.load_input(JSON.generate("replies" => [reply("T1")])) }

    assert_match(/commit SHA/, error.message)
  end

  def test_load_input_rejects_an_unknown_decision
    input = JSON.generate("replies" => [reply("T1", "ignored")])

    assert_raises(RuntimeError) { PrThreads.load_input(input) }
  end

  def test_reply_body_never_starts_with_the_command
    body = PrThreads.reply_body({ "decision" => "declined", "body" => "/ai-fix again" })

    assert body.start_with?("💬 Not changed. /ai-fix")
    assert_includes body, PrThreads::REPLY_MARKER
  end

  def test_post_reacts_to_fixed_threads_and_replies_to_the_others
    threads = [thread("T1", note("Leak.", author: BOT, id: 11)), thread("T2", note("Rename.", id: 12)), thread("T3", note("Why?", id: 13))]
    client = FakeClient.new

    result = post([reply("T1"), reply("T2", "declined"), reply("T3", "question")], threads, client)

    assert_equal "posted", result[:status]
    assert_equal [11], client.reactions
    assert_equal %w[T2 T3], client.replies.map(&:first)
    assert_empty client.resolved
  end

  def test_summary_has_counts_a_row_for_each_thread_and_no_zero_counts
    threads = [thread("T1", note("Leak.", author: BOT, id: 11)), thread("T2", note("Rename.", id: 12))]
    client = FakeClient.new

    post([reply("T1", "fixed", "Closes the file.\nAlways."), reply("T2", "declined", "Uses a | pipe.")], threads, client)
    summary = client.comments.first

    assert summary.start_with?("### ai-fix: ✅ 1 · 💬 1\n\nCommit: `abcdef1`")
    assert_includes summary, "| ✅ | [A.swift:3](https://github.com/o/r/pull/1#discussion_r11) · coderabbitai | Closes the file. Always. |"
    assert_includes summary, "| 💬 | [A.swift:3](https://github.com/o/r/pull/1#discussion_r12) · alice | Uses a \\| pipe. |"
    assert_includes summary, "**Verify: skipped.**"
    assert summary.end_with?(PrThreads::SUMMARY_MARKER)
  end

  def test_summary_lists_a_review_decision
    reviews = [review("bob", "CHANGES_REQUESTED", "Add tests.").merge("url" => "https://github.com/o/r/pull/1#pullrequestreview-9")]
    client = FakeClient.new

    PrThreads.post([{ "review_id" => 9, "decision" => "fixed", "body" => "Added tests." }], commit: "abcdef1", verify: {},
                   client: client, threads: [], reviews: reviews)

    assert_empty client.reactions
    assert_includes client.comments.first, "| ✅ | [review](https://github.com/o/r/pull/1#pullrequestreview-9) · bob | Added tests. |"
  end

  def test_verify_folds_the_goals_when_all_are_proved
    lines = PrThreads.verify_lines(
      "level" => "behavior",
      "checks" => [{ "name" => "`pnpm check`", "result" => "passed" }, { "name" => "`pnpm test`", "result" => "passed", "note" => "1433 tests." }],
      "goals" => [{ "goal" => "The route returns 409.", "result" => "proved", "evidence" => "A unit test proved it." }]
    )

    assert_equal "**Verify: behavior. 1 of 1 goals proved.**", lines[0]
    assert_equal "- ✅ `pnpm check`\n- ✅ `pnpm test`: 1433 tests.", lines[1]
    assert_includes lines[2], "<details><summary>Goals (1 proved)</summary>"
    assert_includes lines[2], "- ✅ The route returns 409. A unit test proved it."
  end

  def test_verify_shows_the_goals_when_one_is_not_proved
    lines = PrThreads.verify_lines(
      "level" => "behavior", "checks" => [],
      "goals" => [{ "goal" => "A.", "result" => "proved" }, { "goal" => "B.", "result" => "not proved", "evidence" => "No simulator." }]
    )

    assert_equal "**Verify: behavior. 1 of 2 goals proved.**", lines[0]
    assert_equal "- ✅ A.\n- ⚠️ B. No simulator.", lines[1]
  end

  def test_verify_ends_a_goal_with_a_period_before_the_evidence
    lines = PrThreads.verify_lines("level" => "build", "goals" => [{ "goal" => "It stops at limit", "result" => "failed", "evidence" => "The test got 4." }])

    assert_equal "- ❌ It stops at limit. The test got 4.", lines[1]
  end

  def test_post_with_resolve_resolves_each_fixed_thread
    threads = [thread("T1", note("Leak.", author: BOT)), thread("T2", note("Rename.")), thread("T3", note("Nit.", author: BOT))]
    client = FakeClient.new

    result = post([reply("T1"), reply("T2"), reply("T3", "declined")], threads, client, resolve: true)

    assert_equal %w[T1 T2], result[:resolved]
    assert client.comments.first.start_with?("### ai-fix: ✅ 2 · 💬 1")
  end

  def test_post_continues_when_resolve_fails
    client = FakeClient.new(reject_resolve: true)
    log = StringIO.new

    result = post([reply("T1")], [thread("T1", note("Leak.", author: BOT))], client, resolve: true, log: log)

    assert_equal [], result[:resolved]
    assert_match(/Could not resolve thread T1/, log.string)
  end

  def test_exit_command_writes_the_file
    Dir.mktmpdir do |dir|
      file = File.join(dir, "exit.json")
      out, status = Open3.capture2("ruby", File.join(__dir__, "pr_threads.rb"), "exit", "--file", file,
                                   "--status", "done", "--message", "Fixed 2 threads.")

      assert status.success?, out
      assert_equal({ "status" => "done", "message" => "Fixed 2 threads." }, JSON.parse(File.read(file)))
    end
  end

  def test_cost_target_is_the_latest_summary_without_a_cost
    old = { "id" => 1, "body" => "Old.\n#{PrThreads::SUMMARY_MARKER}" }
    other = { "id" => 2, "body" => "LGTM" }
    latest = { "id" => 3, "body" => "New.\n#{PrThreads::SUMMARY_MARKER}" }

    assert_equal 3, PrThreads.cost_target([old, latest, other])["id"]
  end

  def test_cost_target_skips_a_summary_that_has_a_cost
    priced = { "id" => 3, "body" => "New.\n#{PrThreads::SUMMARY_MARKER}\n\n$0.10 #{PostReview::COST_MARKER}" }
    old = { "id" => 1, "body" => "Old.\n#{PrThreads::SUMMARY_MARKER}" }

    assert_nil PrThreads.cost_target([old, priced])
  end

  def test_post_rejects_unknown_threads_and_posts_nothing
    client = FakeClient.new

    result = post([reply("T9")], [], client)

    assert_equal "error", result[:status]
    assert_empty client.reactions
    assert_empty client.replies
    assert_empty client.comments
  end
end
