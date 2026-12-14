#!/usr/bin/env ruby

require "json"
require "open3"
require "optparse"
require "set"

module PostReview
  BADGE_COLORS = { "P1" => "red", "P2" => "yellow", "P3" => "green" }.freeze
  SEVERITIES = BADGE_COLORS.keys.freeze
  TYPE_EMOJIS = { "issue" => "🐛", "suggestion" => "💡", "nitpick" => "🧹", "question" => "❓" }.freeze
  TYPE_PATTERN = /\A(#{TYPE_EMOJIS.keys.join("|")}):\s*/
  BLOCKING = %w[P1].freeze
  LGTM_HEADING = "## ✅ LGTM"
  SUPERSEDED_BODY = "_superseded by newer review_"
  FINDING_MARKER = "<!-- review-fix-finding -->"
  REVIEW_MARKER = "<!-- review-fix-review -->"
  REPLY_LIMIT = 2000
  TRUSTED_ASSOCIATIONS = %w[OWNER MEMBER COLLABORATOR].freeze
  EXITS = %w[done nothing error].freeze
  NO_EXIT_MESSAGE = "The run ended without an exit result."
  COST_MARKER = "<!-- review-fix-cost -->"
  BADGE_PATTERN = %r{\A<sub><sub>!\[(P[1-3]) Badge\]\([^)]*\)</sub></sub>\s*}
  REPO_PATTERN = %r{\A[A-Za-z0-9._-]+/[A-Za-z0-9._-]+\z}
  HUNK_PATTERN = /\A@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@/
  THREADS_QUERY = <<~GRAPHQL
    query($owner: String!, $repo: String!, $pr: Int!) {
      repository(owner: $owner, name: $repo) {
        pullRequest(number: $pr) {
          author { login }
          reviewThreads(first: 100) {
            nodes { id isResolved isOutdated path line originalLine comments(first: 50) { nodes { databaseId body authorAssociation author { login } } } }
          }
        }
      }
    }
  GRAPHQL

  module_function

  DECISIONS = %w[keep close].freeze
  NO_DECISION = "no decision"

  def exit_record(status, message)
    raise "--status must be one of #{EXITS.join(', ')}, got #{status.inspect}" unless EXITS.include?(status)

    { status: status, message: message.to_s.strip }
  end

  def write_exit(file, status, message)
    raise "--file is required" unless file

    File.write(file, JSON.generate(exit_record(status, message)))
  end

  def read_exit(file)
    record = JSON.parse(File.read(file))
    status = EXITS.include?(record["status"]) ? record["status"] : "error"
    message = record["message"].to_s.strip
    { status: status, message: message.empty? ? NO_EXIT_MESSAGE : message }
  rescue SystemCallError, JSON::ParserError, TypeError
    { status: "error", message: NO_EXIT_MESSAGE }
  end

  def failure_comment(name, message, run_url)
    "⚠️ **#{name} failed.** #{message} [Open the run](#{run_url})"
  end

  def check_exit(file:, name:, run_url:, dry_run:, summary_path: ENV.fetch("GITHUB_STEP_SUMMARY", nil), post: nil)
    record = read_exit(file)
    File.write(summary_path, "#{name} exit: #{record[:status]}. #{record[:message]}\n", mode: "a") if summary_path
    post&.call(failure_comment(name, record[:message], run_url)) if record[:status] == "error" && !dry_run
    record
  end

  def load_input(json)
    input = JSON.parse(json)
    raise "input must be a JSON object with findings and threads" unless input.is_a?(Hash)

    [validate_findings(input.fetch("findings", [])), validate_decisions(input.fetch("threads", []))]
  end

  def validate_decisions(decisions)
    raise "threads must be a JSON array" unless decisions.is_a?(Array)

    decisions.each_with_index do |decision, index|
      raise "thread decision #{index} has no id" unless decision["id"]
      raise "thread decision #{index} has decision #{decision['decision']}" unless DECISIONS.include?(decision["decision"])
    end
  end

  def validate_findings(findings)
    raise "findings must be a JSON array" unless findings.is_a?(Array)

    findings.each_with_index do |finding, index|
      missing = %w[path line severity body].reject { |key| finding.key?(key) }
      raise "finding #{index} has no #{missing.join(', ')}" unless missing.empty?
      raise "finding #{index} has severity #{finding['severity']}" unless SEVERITIES.include?(finding["severity"])
    end
  end

  def lgtm?(findings)
    findings.none? { |finding| BLOCKING.include?(finding["severity"]) }
  end

  def new_findings(findings)
    findings.reject { |finding| finding["reported"] || finding["thread_id"] }
  end

  def own_thread?(thread)
    thread_comments(thread).first.to_s.include?(FINDING_MARKER)
  end

  def own_open_threads(threads)
    threads.select { |thread| !thread["isResolved"] && own_thread?(thread) }
  end

  def current_threads(threads)
    own_open_threads(threads).reject { |thread| thread["isOutdated"] }
  end

  def answered_threads(threads)
    threads.select { |thread| own_thread?(thread) && thread_comments(thread).length > 1 }
  end

  def trusted_reply?(comment, pr_author)
    author = comment.dig("author", "login")
    (!author.nil? && author == pr_author) || TRUSTED_ASSOCIATIONS.include?(comment["authorAssociation"])
  end

  def answered_summary(thread, pr_author: nil)
    replies = thread.dig("comments", "nodes").drop(1).map do |comment|
      body = comment["body"].to_s.strip
      body = "#{body[0, REPLY_LIMIT]}…" if body.length > REPLY_LIMIT
      { author: comment.dig("author", "login"), counts: trusted_reply?(comment, pr_author), body: body }
    end
    thread_summary(thread).merge(original_line: thread["originalLine"], resolved: thread["isResolved"],
                                 outdated: thread["isOutdated"], replies: replies)
  end

  def thread_plan(threads, decisions)
    by_id = decisions.to_h { |decision| [decision["id"], decision] }
    own_open_threads(threads).map do |thread|
      decision = by_id[thread["id"]]
      action, reason =
        if thread_comments(thread).any? { |body| !body.include?(FINDING_MARKER) }
          [:keep, "it has a reply"]
        elsif thread["isOutdated"]
          [:delete, "outdated"]
        elsif decision.nil?
          [:keep, NO_DECISION]
        else
          [decision["decision"] == "close" ? :delete : :keep, decision["reason"]]
        end
      { thread: thread, action: action, reason: reason }
    end
  end

  def on_open_threads(findings, open_ids, log:)
    findings.map do |finding|
      id = finding["thread_id"]
      next finding if id.nil? || open_ids.include?(id)

      log.puts("Posted #{finding['path']}:#{finding['line']} again: thread #{id} is not an open thread of an earlier run")
      finding.except("thread_id")
    end
  end

  def without_deleted_threads(findings, deleted_ids)
    findings.map { |finding| deleted_ids.include?(finding["thread_id"]) ? finding.except("thread_id") : finding }
  end

  def thread_summary(thread)
    first_line = thread_comments(thread).first.to_s.lines.first.to_s.strip
    severity = first_line[BADGE_PATTERN, 1]
    { id: thread["id"], path: thread["path"], line: thread["line"], severity: severity,
      title: first_line.sub(BADGE_PATTERN, "").delete_prefix("**").delete_suffix("**") }
  end

  def thread_comments(thread)
    thread.dig("comments", "nodes").to_a.map { |comment| comment["body"].to_s }
  end

  def superseded_review?(review)
    body = review["body"].to_s
    body != SUPERSEDED_BODY && (body.include?(REVIEW_MARKER) || body.start_with?(LGTM_HEADING))
  end

  def review_body(findings)
    blocking = findings.count { |finding| BLOCKING.include?(finding["severity"]) }
    lines =
      if blocking.positive?
        ["Found #{blocking} blocking #{plural('issue', blocking)}."]
      else
        [LGTM_HEADING, "", findings.empty? ? "No issues found." : "No blocking issues."]
      end
    lines += ["", severity_counts(findings)] unless findings.empty?
    (lines + ["", REVIEW_MARKER]).join("\n")
  end

  def badge(severity)
    "![#{severity} Badge](https://img.shields.io/badge/#{severity}-#{BADGE_COLORS[severity]}?style=flat)"
  end

  def count_badge(severity, count)
    "![#{severity}: #{count}](https://img.shields.io/badge/#{severity}-#{count}-gray?labelColor=#{BADGE_COLORS[severity]}&style=flat)"
  end

  def severity_counts(findings)
    SEVERITIES.map { |severity| count_badge(severity, findings.count { |finding| finding['severity'] == severity }) }.join(" ")
  end

  def comment_body(finding)
    severity = finding["severity"]
    title, rest = finding["body"].split("\n", 2)
    title = title.sub(TYPE_PATTERN) { "#{TYPE_EMOJIS[Regexp.last_match(1)]} " }
    ["<sub><sub>#{badge(severity)}</sub></sub>  **#{title}**", rest, "", FINDING_MARKER].compact.join("\n")
  end

  def diff_lines(diff)
    lines = Hash.new { |hash, path| hash[path] = Set.new }
    path = nil
    new_line = nil
    diff.each_line(chomp: true) do |row|
      if new_line && row.start_with?("+", " ")
        lines[path] << new_line if path
        new_line += 1
      elsif new_line && row.start_with?("-", "\\")
        next
      elsif (match = HUNK_PATTERN.match(row))
        new_line = match[1].to_i
      else
        new_line = nil
        path = nil if row.start_with?("diff --git ")
        path = row.delete_prefix("+++ b/") if row.start_with?("+++ b/")
      end
    end
    lines
  end

  def in_diff?(finding, diff_lines)
    diff_lines.nil? || diff_lines.fetch(finding["path"], Set.new).include?(finding["line"].to_i)
  end

  def review_payload(findings, commit_id:, body:, diff_lines: nil)
    inline, outside = new_findings(findings).partition { |finding| in_diff?(finding, diff_lines) }
    {
      commit_id: commit_id,
      event: "COMMENT",
      body: with_listed_findings(body, outside),
      comments: inline.map do |finding|
        { path: finding["path"], line: finding["line"], side: "RIGHT", body: comment_body(finding) }
      end
    }
  end

  # GitHub rejects the whole review when one comment targets a line outside the diff.
  def fallback_payload(findings, commit_id:, body:)
    { commit_id: commit_id, event: "COMMENT", body: with_listed_findings(body, new_findings(findings)), comments: [] }
  end

  def with_listed_findings(body, findings)
    return body if findings.empty?

    listed = findings.map { |finding| "- `#{finding['path']}:#{finding['line']}` #{comment_body(finding)}" }
    ([body, ""] + listed).join("\n")
  end

  def load_execution(json)
    messages = JSON.parse(json)
    result = Array(messages.is_a?(Hash) ? [messages] : messages).reverse.find { |message| message["type"] == "result" }
    raise "the execution file has no result message" unless result

    result
  end

  COST_EMOJIS = [[0.5, "🍬"], [2, "☕"], [5, "🍕"], [10, "🍔"], [25, "🍣"], [50, "🎮"], [100, "🎢"], [250, "✈️"]].freeze
  MODEL_EMOJIS = { "opus" => "🚀", "sonnet" => "🛫", "haiku" => "🛵", "fable" => "🪄" }.freeze

  def cost_line(result)
    usage = result.fetch("modelUsage", {})
    models = usage.map do |model, model_usage|
      label = "#{model_emoji(model)} #{model}"
      usage.size == 1 ? label : "#{label} #{dollars(model_usage['costUSD'])}"
    end
    parts = ["#{cost_emoji(result['total_cost_usd'])} #{dollars(result['total_cost_usd'])}", *models,
             "⏳ #{duration(result['duration_api_ms'])}/#{duration(result['duration_ms'])}"]
    "#{parts.join(' · ')} #{COST_MARKER}"
  end

  def cost_emoji(amount)
    COST_EMOJIS.find { |limit, _| amount.to_f < limit }&.last || "🔥💸"
  end

  def model_emoji(model)
    MODEL_EMOJIS.find { |family, _| model.downcase.include?(family) }&.last || "🤖"
  end

  def duration(milliseconds)
    seconds = (milliseconds.to_i / 1000.0).round
    seconds < 60 ? "#{seconds}s" : "#{seconds / 60}m#{seconds % 60}s"
  end

  def cost_target(reviews, commit)
    reviews.reverse.find do |review|
      body = review["body"].to_s
      review["commit_id"] == commit && body.include?(REVIEW_MARKER) && !body.include?(COST_MARKER)
    end
  end

  def dollars(amount)
    format("$%.2f", amount.to_f)
  end

  def plural(word, count)
    count == 1 ? word : "#{word}s"
  end

  class GitHubClient
    def initialize(repo:, pr:)
      raise "--repo must be OWNER/NAME, got #{repo.inspect}" unless REPO_PATTERN.match?(repo.to_s)

      @repo = repo
      @pr = pr
    end

    def reviews
      JSON.parse(run("gh", "api", "--paginate", "--slurp", "repos/#{@repo}/pulls/#{@pr}/reviews")).flatten
    end

    def review_ids_to_supersede
      reviews.select { |review| PostReview.superseded_review?(review) }.map { |review| review["id"] }
    end

    def review_threads
      pull_request.dig("reviewThreads", "nodes").to_a
    end

    def pr_author
      pull_request.dig("author", "login")
    end

    private def pull_request
      @pull_request ||= begin
        owner, name = @repo.split("/")
        response = run("gh", "api", "graphql", "-f", "query=#{THREADS_QUERY}",
                       "-f", "owner=#{owner}", "-f", "repo=#{name}", "-F", "pr=#{@pr}")
        body = JSON.parse(response)
        body.dig("data", "repository", "pullRequest") or
          raise "GitHub returned no data for PR #{@pr} in #{@repo}. #{body['errors'].to_a.map { |error| error['message'] }.join(' ')}".strip
      end
    end

    # resolveReviewThread needs the Contents: write App permission, so the script deletes the comments instead.
    def delete_thread(thread)
      thread.dig("comments", "nodes").to_a.each do |comment|
        run("gh", "api", "-X", "DELETE", "repos/#{@repo}/pulls/comments/#{comment['databaseId']}")
      end
    end

    def supersede(review_id)
      update_review(review_id, SUPERSEDED_BODY)
      true
    rescue RuntimeError
      false
    end

    def update_review(review_id, body)
      run("gh", "api", "-X", "PUT", "repos/#{@repo}/pulls/#{@pr}/reviews/#{review_id}", "-f", "body=#{body}")
    end

    def post_review(payload)
      run("gh", "api", "repos/#{@repo}/pulls/#{@pr}/reviews", "--input", "-", stdin_data: JSON.generate(payload))
    end

    # GitHub refuses the diff of a very large PR. The post then falls back to the review body on a rejected line.
    def diff_lines
      PostReview.diff_lines(run("gh", "pr", "diff", @pr.to_s, "--repo", @repo))
    rescue RuntimeError
      nil
    end

    def head_commit
      run("gh", "pr", "view", @pr.to_s, "--repo", @repo, "--json", "headRefOid", "--jq", ".headRefOid").strip
    end

    def dry_run?
      false
    end

    private

    def run(*command, stdin_data: nil)
      stdout, stderr, status = Open3.capture3(*command, stdin_data: stdin_data)
      raise "#{command.first(3).join(' ')} failed: #{stderr.strip}" unless status.success?

      stdout
    end
  end

  class DryRunClient
    def initialize(reader:, out: $stderr, summary_path: nil)
      @reader = reader
      @out = out
      @summary_path = summary_path
    end

    def head_commit
      @reader.head_commit
    end

    def review_ids_to_supersede
      @reader.review_ids_to_supersede
    end

    def diff_lines
      @reader.diff_lines
    end

    def review_threads
      @reader.review_threads
    end

    def supersede(_review_id)
      true
    end

    def delete_thread(_thread); end

    def post_review(payload)
      @out.puts(JSON.pretty_generate(payload))
      File.write(@summary_path, summary(payload), mode: "a") if @summary_path
    end

    def dry_run?
      true
    end

    private

    def summary(payload)
      comments = payload[:comments].map { |comment| "#### `#{comment[:path]}:#{comment[:line]}`\n\n#{comment[:body]}\n" }
      (["## AI review (dry run)", "", payload[:body], ""] + comments).join("\n")
    end
  end

  def run(findings, decisions:, client:, commit:, log: $stdout)
    head = client.head_commit
    if head != commit
      return { status: "stale", message: "The PR head is #{head}, but the review is of #{commit}. Nothing posted." }
    end

    plan = thread_plan(client.review_threads, decisions)
    missing = plan.select { |item| item[:reason] == NO_DECISION }.map { |item| item[:thread]["id"] }
    unless missing.empty?
      return { status: "missing_decisions", missing: missing,
               message: "No decision for threads: #{missing.join(', ')}. Nothing posted." }
    end
    prefix = client.dry_run? ? "[dry run] " : ""
    superseded_ids = client.review_ids_to_supersede
    deleted_ids = plan.filter_map do |item|
      thread = item[:thread]
      label = "thread #{thread['id']} (#{thread['path']}:#{thread['line']}): #{item[:reason]}"
      if item[:action] == :keep
        log.puts("#{prefix}Kept #{label}")
        next
      end

      begin
        client.delete_thread(thread)
        log.puts("#{prefix}Deleted #{label}")
        thread["id"]
      rescue RuntimeError => e
        log.puts("Could not delete thread #{thread['id']}: #{e.message}")
        nil
      end
    end
    findings = on_open_threads(without_deleted_threads(findings, deleted_ids), plan.map { |item| item[:thread]["id"] }, log: log)

    body = review_body(findings)
    commit_id = commit
    diff_lines = client.diff_lines
    outside_diff = new_findings(findings).reject { |finding| in_diff?(finding, diff_lines) }
    outside_diff.each { |finding| log.puts("#{prefix}Listed #{finding['path']}:#{finding['line']} in the review body: outside the diff") }

    begin
      client.post_review(review_payload(findings, commit_id: commit_id, body: body, diff_lines: diff_lines))
    rescue RuntimeError => e
      raise if new_findings(findings).empty?

      log.puts("Inline review failed, posting findings in the review body: #{e.message}")
      client.post_review(fallback_payload(findings, commit_id: commit_id, body: body))
    end
    log.puts("#{prefix}Posted #{lgtm?(findings) ? 'LGTM review' : 'review with blocking findings'}")
    superseded_ids.each do |id|
      log.puts("#{prefix}#{client.supersede(id) ? 'Superseded' : 'Skipped (not ours)'} review #{id}")
    end
    { status: "posted", review: lgtm?(findings) ? "lgtm" : "blocking", dry_run: client.dry_run?,
      new_comments: new_findings(findings).size, outside_diff: outside_diff.size,
      kept: plan.select { |item| item[:action] == :keep }.map { |item| item[:thread]["id"] },
      deleted: deleted_ids }
  end

  def working_tree
    repo, = Open3.capture2e("gh", "repo", "view", "--json", "nameWithOwner", "--jq", ".nameWithOwner")
    head, = Open3.capture2e("git", "rev-parse", "HEAD")
    repo = repo.strip
    raise "Run the script from the PR working tree. The current directory is not a GitHub repository." unless REPO_PATTERN.match?(repo)

    [repo, head.strip]
  end

  def finish(result, exit_code)
    puts(JSON.generate(result))
    exit(exit_code)
  end
end

if $PROGRAM_NAME == __FILE__
  command = ARGV.shift
  usage = "Usage: post_review.rb (threads | post --input FILE [--dry-run] | cost --execution-file FILE [--dry-run]) --pr N\n" \
          "       post_review.rb exit --file FILE --status done|nothing|error --message TEXT\n" \
          "       post_review.rb check-exit --file FILE --pr N --name NAME [--dry-run]"
  options = { dry_run: false }
  OptionParser.new do |parser|
    parser.banner = usage
    parser.on("--pr N", Integer) { |value| options[:pr] = value }
    parser.on("--input FILE") { |value| options[:input] = value }
    parser.on("--execution-file FILE") { |value| options[:execution_file] = value }
    parser.on("--file FILE") { |value| options[:file] = value }
    parser.on("--status STATUS") { |value| options[:status] = value }
    parser.on("--message TEXT") { |value| options[:message] = value }
    parser.on("--name NAME") { |value| options[:name] = value }
    parser.on("--dry-run") { options[:dry_run] = true }
  end.parse!
  if command == "exit"
    begin
      PostReview.write_exit(options[:file], options[:status], options[:message])
      PostReview.finish({ status: "ok", file: options[:file] }, 0)
    rescue RuntimeError, SystemCallError => e
      PostReview.finish({ status: "error", message: e.message }, 2)
    end
  end
  if command == "check-exit"
    PostReview.finish({ status: "error", message: usage }, 2) unless options[:file] && options[:pr] && options[:name]

    repo = ENV.fetch("GITHUB_REPOSITORY") { PostReview.working_tree.first }
    run_url = "#{ENV.fetch('GITHUB_SERVER_URL', 'https://github.com')}/#{repo}/actions/runs/#{ENV.fetch('GITHUB_RUN_ID', '')}"
    post = lambda do |body|
      _, stderr, status = Open3.capture3("gh", "api", "repos/#{repo}/issues/#{options[:pr]}/comments", "-f", "body=#{body}")
      warn("Could not post the failure comment: #{stderr.strip}") unless status.success?
    end
    record = PostReview.check_exit(file: options[:file], name: options[:name], run_url: run_url,
                                   dry_run: options[:dry_run], post: post)
    PostReview.finish(record, record[:status] == "error" ? 1 : 0)
  end
  required = { "threads" => nil, "post" => :input, "cost" => :execution_file }
  unless required.key?(command) && options[:pr] && (required[command].nil? || options[required[command]])
    PostReview.finish({ status: "error", message: usage }, 2)
  end

  begin
    repo, local_head = PostReview.working_tree
    github = PostReview::GitHubClient.new(repo: repo, pr: options[:pr])

    if command == "threads"
      pr_head = github.head_commit
      if pr_head != local_head
        PostReview.finish({ status: "error", message: "The working tree (#{local_head}) is not the head of PR #{options[:pr]} in #{repo} (#{pr_head})." }, 2)
      end
      all_threads = github.review_threads
      threads = PostReview.current_threads(all_threads).map { |thread| PostReview.thread_summary(thread) }
      answered = PostReview.answered_threads(all_threads).map { |thread| PostReview.answered_summary(thread, pr_author: github.pr_author) }
      PostReview.finish({ status: "ok", threads: threads, answered: answered }, 0)
    end

    if command == "cost"
      result = PostReview.load_execution(File.read(options[:execution_file]))
      line = PostReview.cost_line(result)
      summary_path = ENV.fetch("GITHUB_STEP_SUMMARY", nil)
      File.write(summary_path, "\n## Review cost\n\n#{line}\n", mode: "a") if summary_path
      cost = { cost_usd: result["total_cost_usd"], line: line }
      PostReview.finish(cost.merge(status: "summary"), 0) if options[:dry_run]

      review = PostReview.cost_target(github.reviews, local_head)
      PostReview.finish(cost.merge(status: "no_review"), 0) unless review

      github.update_review(review["id"], "#{review['body']}\n\n#{line}")
      PostReview.finish(cost.merge(status: "posted", review_id: review["id"]), 0)
    end

    findings, decisions = PostReview.load_input(File.read(options[:input]))
    client = github
    client = PostReview::DryRunClient.new(reader: github, summary_path: ENV.fetch("GITHUB_STEP_SUMMARY", nil)) if options[:dry_run]
    result = PostReview.run(findings, decisions: decisions, client: client, commit: local_head, log: $stderr)
    PostReview.finish(result, result[:status] == "missing_decisions" ? 1 : 0)
  rescue RuntimeError, JSON::ParserError, KeyError => e
    PostReview.finish({ status: "error", message: e.message }, 2)
  end
end
