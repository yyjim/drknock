require "minitest/autorun"
require "tmpdir"
require_relative "collect_threads"

class CollectThreadsTest < Minitest::Test
  USER = { "login" => "alice", "__typename" => "User" }.freeze
  BOT = { "login" => "review-bot", "__typename" => "Bot" }.freeze

  def comment(author, body)
    { "author" => author, "body" => body, "url" => "https://example.com/#{body.hash}" }
  end

  def thread(*comments)
    { "isResolved" => true, "path" => "A.swift", "line" => 3, "comments" => { "nodes" => comments } }
  end

  def pr(number, threads, head: "feat/x", labels: [], body: "")
    { "number" => number, "title" => "PR #{number}", "url" => "u#{number}", "merged" => true,
      "headRefName" => head, "body" => body, "author" => { "login" => "alice" },
      "labels" => { "nodes" => labels.map { |name| { "name" => name } } },
      "reviewThreads" => { "nodes" => threads } }
  end

  def test_keeps_replied_threads_and_lists_unanswered_bot_findings
    badge = "<sub><sub>![P1 Badge](https://x)</sub></sub> **Crash on nil.**"
    prs = [pr(1, [thread(comment(BOT, badge)), thread(comment(BOT, "finding"), comment(USER, "Won't fix"))])]
    report = CollectThreads.threads_report(prs).dig("prs", 0)

    assert_equal 1, report["threads"].length
    assert_equal [true, false], report["threads"].first["comments"].map { |c| c["bot"] }
    assert_equal [{ "author" => "review-bot", "path" => "A.swift", "line" => 3, "severity" => "P1", "resolved" => true,
                    "title" => "**Crash on nil.**" }], report["bot_findings"]
  end

  def test_keeps_a_resolved_human_finding_without_a_reply
    report = CollectThreads.threads_report([pr(1, [thread(comment(USER, "Use a guard here."))])])

    assert_equal ["Use a guard here."], report.dig("prs", 0, "threads", 0, "comments").map { |c| c["body"] }
  end

  def test_lists_findings_from_bot_review_bodies
    review = { "author" => BOT, "body" => "Found 1 blocking issue.\n\n- `B.swift:200` <sub><sub>![P1 Badge](https://x)</sub></sub>  **Nil crash.**" }
    discussion = [thread(comment(USER, "a"), comment(USER, "b"))]
    report = CollectThreads.threads_report([pr(1, discussion).merge("reviews" => { "nodes" => [review] })])

    assert_equal [{ "author" => "review-bot", "severity" => "P1", "finding" => "- `B.swift:200` **Nil crash.**" }],
                 report.dig("prs", 0, "bot_review_findings")
  end

  def test_reads_p0_badges_and_listed_findings_without_a_line
    assert_equal "P0", CollectThreads.severity("![P0 Badge](https://x)")
    review = { "author" => BOT, "body" => "- `Foo.swift:` **No line.**" }
    report = CollectThreads.threads_report([pr(1, [thread(comment(USER, "a"), comment(USER, "b"))]).merge("reviews" => { "nodes" => [review] })])

    assert_equal ["- `Foo.swift:` **No line.**"], report.dig("prs", 0, "bot_review_findings").map { |f| f["finding"] }
  end

  def test_deleted_users_are_not_bots
    summary = CollectThreads.comment_summary({ "author" => nil, "body" => "Intentional." })

    assert_equal false, summary["bot"]
  end

  def test_agent_markers_from_a_user_account_count_as_bot
    finding = "<sub><sub>![P2 Badge](https://x)</sub></sub> **Leak.**\n\n<!-- review-fix-finding -->"
    reply = "✅ Fixed.\n\n<!-- ai-fix-reply -->"
    prs = [pr(1, [thread(comment(USER, finding)), thread(comment(USER, finding), comment(USER, reply), comment(USER, "Thanks"))])]
    report = CollectThreads.threads_report(prs).dig("prs", 0)

    assert_equal ["alice"], report["bot_findings"].map { |f| f["author"] }
    assert_equal [true, true, false], report["threads"].first["comments"].map { |c| c["bot"] }
    assert_equal 1, report["human_comments"]
  end

  def test_marks_truncated_threads_and_comments
    long = thread(comment(USER, "a"), comment(USER, "b"))
    long["comments"]["totalCount"] = 80
    report = CollectThreads.threads_report([pr(1, [long]).tap { |p| p["reviewThreads"]["totalCount"] = 150 }])

    assert report.dig("prs", 0, "threads_truncated")
    refute report.dig("prs", 0, "reviews_truncated")
    assert report.dig("prs", 0, "threads", 0, "truncated")
  end

  def test_drops_prs_without_discussion_but_counts_them
    report = CollectThreads.threads_report([pr(1, [thread(comment(USER, "nit")).merge("isResolved" => false)])])

    assert_empty report["prs"]
    assert_equal 1, report["pr_count"]
  end

  def test_excludes_refine_rules_prs_from_threads
    discussion = [thread(comment(USER, "a"), comment(USER, "b"))]
    prs = [pr(1, discussion, head: "refine-rules/2026-11-10"), pr(2, discussion, labels: ["refine-rules"]), pr(3, discussion)]

    assert_equal [3], CollectThreads.threads_report(prs)["prs"].map { |p| p["number"] }
  end

  def test_history_reports_merged_state_and_body
    prs = [{ "number" => 5, "url" => "u5", "state" => "MERGED", "body" => "rules" }, { "number" => 6, "url" => "u6", "state" => "CLOSED" }]

    assert_equal [{ "number" => 5, "url" => "u5", "merged" => true, "body" => "rules" },
                  { "number" => 6, "url" => "u6", "merged" => false, "body" => "" }], CollectThreads.history_report(prs)["prs"]
  end

  def test_clean_strips_badges_markers_and_details
    body = "<!-- marker --><sub><sub>![P3 Badge](https://x)</sub></sub> **finding** <details>long</details>"

    assert_equal "**finding**", CollectThreads.clean(body)
  end

  def test_clean_truncates_long_bodies
    assert_equal CollectThreads::BODY_LIMIT + 1, CollectThreads.clean("a" * 5000).length
  end

  def test_sorts_prs_by_human_comments_and_skips_prs_without_discussion
    busy = pr(2, [thread(comment(USER, "a"), comment(USER, "b")), thread(comment(BOT, "x"), comment(USER, "c"))])
    quiet = pr(1, [thread(comment(BOT, "x"), comment(USER, "Won't fix"))])
    silent = pr(3, [])
    report = CollectThreads.threads_report([quiet, silent, busy])

    assert_equal [2, 1], report["prs"].map { |item| item["number"] }
    assert_equal [3, 1], report["prs"].map { |item| item["human_comments"] }
  end

  def test_groups_split_by_pr_count_and_size
    small = { "number" => 1, "body" => "x" }
    large = { "number" => 2, "body" => "x" * CollectThreads::GROUP_BYTES }
    assert_equal [20, 5], CollectThreads.groups([small] * 25).map(&:length)
    assert_equal [[1], [2], [1]], CollectThreads.groups([small, large, small]).map { |group| group.map { |pr| pr["number"] } }
  end

  def test_writes_each_group_to_a_file
    Dir.mktmpdir do |dir|
      paths = CollectThreads.write_groups([{ "number" => 1 }] * 21, dir)

      assert_equal %w[group-1.json group-2.json], paths.map { |path| File.basename(path) }
      assert_equal 1, JSON.parse(File.read(paths.last))["prs"].length
    end
  end
end
