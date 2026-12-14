#!/usr/bin/env ruby

require "json"
require "open3"
require "optparse"
require_relative "../../review-fix/scripts/post_review"

module PrThreads
  REPLY_MARKER = "<!-- ai-fix-reply -->"
  SUMMARY_MARKER = "<!-- ai-fix-summary -->"
  OWN_MARKERS = [REPLY_MARKER, SUMMARY_MARKER, "<!-- review-fix-review -->"].freeze
  COMMAND = "/ai-fix"
  DECISIONS = { "fixed" => "✅", "declined" => "💬", "question" => "❓" }.freeze
  REPLY_LEADS = { "declined" => "💬 Not changed.", "question" => "❓ Question." }.freeze
  CHECK_RESULTS = { "passed" => "✅", "failed" => "❌", "skipped" => "⏭️" }.freeze
  GOAL_RESULTS = { "proved" => "✅", "not proved" => "⚠️", "failed" => "❌" }.freeze
  FIXED_REACTION = "rocket"
  REPO_PATTERN = %r{\A[A-Za-z0-9._-]+/[A-Za-z0-9._-]+\z}
  SHA_PATTERN = /\A\h{7,40}\z/
  PR_QUERY = <<~GRAPHQL
    query($owner: String!, $repo: String!, $pr: Int!) {
      viewer { login }
      repository(owner: $owner, name: $repo) {
        pullRequest(number: $pr) {
          headRefOid headRefName isCrossRepository
          reviewThreads(first: 100) {
            nodes {
              id isResolved isOutdated path line
              comments(first: 50) {
                nodes {
                  databaseId body url createdAt author { login __typename }
                  reactions(content: ROCKET, last: 20) { nodes { createdAt user { login } } }
                }
              }
            }
          }
          reviews(last: 50) { nodes { databaseId state body url author { login __typename } } }
        }
      }
    }
  GRAPHQL
  REPLY_MUTATION = <<~GRAPHQL
    mutation($thread: ID!, $body: String!) {
      addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: $thread, body: $body}) { comment { url } }
    }
  GRAPHQL
  RESOLVE_MUTATION = <<~GRAPHQL
    mutation($thread: ID!) { resolveReviewThread(input: {threadId: $thread}) { thread { isResolved } } }
  GRAPHQL

  module_function

  def comments(thread)
    thread.dig("comments", "nodes").to_a
  end

  def bot?(author, body = nil)
    author.to_h["__typename"] != "User" || body.to_s.include?(PostReview::FINDING_MARKER)
  end

  def answered?(thread, viewer)
    last = comments(thread).last.to_h
    return true if last["body"].to_s.include?(REPLY_MARKER)

    comments(thread).first.to_h.dig("reactions", "nodes").to_a.any? do |reaction|
      reaction.dig("user", "login") == viewer && reaction["createdAt"].to_s >= last["createdAt"].to_s
    end
  end

  def open_threads(threads, comment_id: nil, viewer: nil)
    open = threads.reject { |thread| thread["isResolved"] }
    if comment_id
      target = open.find { |thread| comments(thread).any? { |comment| comment["databaseId"] == comment_id } }
      return [target] if target
    end
    open.reject { |thread| answered?(thread, viewer) }
  end

  def thread_summary(thread)
    root = comments(thread).first.to_h
    {
      id: thread["id"], path: thread["path"], line: thread["line"], outdated: thread["isOutdated"],
      author: root.dig("author", "login"), bot: bot?(root["author"], root["body"]),
      comments: comments(thread).map { |comment| { author: comment.dig("author", "login"), body: comment["body"] } }
    }
  end

  def requested_changes(reviews)
    latest = reviews.group_by { |review| review.dig("author", "login") }.values.map(&:last)
    latest.select do |review|
      body = review["body"].to_s
      review["state"] == "CHANGES_REQUESTED" && !body.strip.empty? && OWN_MARKERS.none? { |marker| body.include?(marker) }
    end.map { |review| { id: review["databaseId"], author: review.dig("author", "login"), body: review["body"] } }
  end

  def command_options(body)
    text = body.to_s.strip
    text = text.delete_prefix(COMMAND).strip if text.start_with?(COMMAND)
    resolve = text.match?(/\A--resolve(\s|\z)/)
    { instructions: resolve ? text.delete_prefix("--resolve").strip : text, resolve: resolve }
  end

  def load_input(json)
    input = JSON.parse(json)
    raise "input must be a JSON object with replies" unless input.is_a?(Hash)

    replies = input.fetch("replies", [])
    raise "replies must be a JSON array" unless replies.is_a?(Array)

    replies.each_with_index do |reply, index|
      raise "reply #{index} needs a thread_id or a review_id" unless reply["thread_id"] || reply["review_id"]
      raise "reply #{index} has decision #{reply['decision']}" unless DECISIONS.key?(reply["decision"])
      raise "reply #{index} has no body" if reply["body"].to_s.strip.empty?
    end
    commit = input["commit"]
    if replies.any? { |reply| reply["decision"] == "fixed" } && !SHA_PATTERN.match?(commit.to_s)
      raise "a fixed reply needs the commit SHA in commit"
    end
    verify = input["verify"]
    raise "verify must be a JSON object" unless verify.nil? || verify.is_a?(Hash)

    [replies, commit, verify || {}]
  end

  def reply_body(reply)
    "#{REPLY_LEADS.fetch(reply['decision'])} #{reply['body'].strip}\n\n#{REPLY_MARKER}"
  end

  def cell(text)
    text.to_s.strip.gsub(/\s*\n\s*/, " ").gsub("|", "\\|")
  end

  def summary_row(reply, threads_by_id, reviews_by_id)
    if reply["thread_id"]
      thread = threads_by_id.fetch(reply["thread_id"])
      root = comments(thread).first.to_h
      place = "[#{File.basename(thread['path'].to_s)}:#{thread['line']}](#{root['url']})"
    else
      root = reviews_by_id.fetch(reply["review_id"])
      place = "[review](#{root['url']})"
    end
    "| #{DECISIONS.fetch(reply['decision'])} | #{place} · #{root.dig('author', 'login')} | #{cell(reply['body'])} |"
  end

  def sentence(text)
    text = text.to_s.strip
    text.empty? || text.end_with?(".", "?", "!") ? text : "#{text}."
  end

  def verify_lines(verify)
    level = verify["level"].to_s
    return ["**Verify: skipped.**"] if level.empty? || level == "none"

    goals = verify["goals"].to_a
    proved = goals.count { |goal| goal["result"] == "proved" }
    heading = goals.empty? ? "**Verify: #{level}.**" : "**Verify: #{level}. #{proved} of #{goals.size} goals proved.**"
    checks = verify["checks"].to_a.map do |check|
      note = check["note"].to_s.strip
      "- #{CHECK_RESULTS.fetch(check['result'], '❔')} #{check['name']}#{": #{note}" unless note.empty?}"
    end
    goal_items = goals.map do |goal|
      evidence = goal["evidence"].to_s.strip
      "- #{GOAL_RESULTS.fetch(goal['result'], '❔')} #{sentence(goal['goal'])}#{" #{evidence}" unless evidence.empty?}"
    end
    lines = [heading, checks.join("\n")]
    unless goal_items.empty?
      lines << if proved == goals.size
                 "<details><summary>Goals (#{proved} proved)</summary>\n\n#{goal_items.join("\n")}\n\n</details>"
               else
                 goal_items.join("\n")
               end
    end
    lines.reject(&:empty?)
  end

  def summary_body(replies, commit:, verify:, threads_by_id:, reviews_by_id:)
    counts = DECISIONS.filter_map do |decision, emoji|
      count = replies.count { |reply| reply["decision"] == decision }
      "#{emoji} #{count}" if count.positive?
    end
    lines = ["### ai-fix: #{counts.join(' · ')}"]
    lines << "Commit: `#{commit.to_s[0, 7]}`" if replies.any? { |reply| reply["decision"] == "fixed" }
    rows = replies.map { |reply| summary_row(reply, threads_by_id, reviews_by_id) }
    lines << ["| | Thread | Result |", "|---|---|---|", *rows].join("\n") unless rows.empty?
    lines.concat(verify_lines(verify))
    lines << SUMMARY_MARKER
    lines.join("\n\n")
  end

  class GitHubClient
    def initialize(repo:, pr:, dry_run: false, out: $stderr)
      raise "--repo must be OWNER/NAME, got #{repo.inspect}" unless REPO_PATTERN.match?(repo.to_s)

      @repo = repo
      @pr = pr
      @dry_run = dry_run
      @out = out
    end

    attr_reader :viewer

    def pull_request
      owner, name = @repo.split("/")
      response = run("gh", "api", "graphql", "-f", "query=#{PR_QUERY}",
                     "-f", "owner=#{owner}", "-f", "repo=#{name}", "-F", "pr=#{@pr}")
      data = JSON.parse(response)["data"].to_h
      @viewer = data.dig("viewer", "login")
      data.dig("repository", "pullRequest") or raise "PR #{@pr} not found in #{@repo}"
    end

    def react(comment_id)
      return @out.puts("[dry run] React #{FIXED_REACTION} to comment #{comment_id}") if @dry_run

      run("gh", "api", "repos/#{@repo}/pulls/comments/#{comment_id}/reactions", "-f", "content=#{FIXED_REACTION}")
    end

    def issue_comment(id)
      JSON.parse(run("gh", "api", "repos/#{@repo}/issues/comments/#{id}"))
    rescue RuntimeError
      nil
    end

    def reply(thread_id, body)
      return @out.puts("[dry run] Reply to #{thread_id}:\n#{body}") if @dry_run

      run("gh", "api", "graphql", "-f", "query=#{REPLY_MUTATION}", "-f", "thread=#{thread_id}", "-f", "body=#{body}")
    end

    def resolve(thread_id)
      return @out.puts("[dry run] Resolve #{thread_id}") if @dry_run

      run("gh", "api", "graphql", "-f", "query=#{RESOLVE_MUTATION}", "-f", "thread=#{thread_id}")
    end

    def issue_comments
      JSON.parse(run("gh", "api", "--paginate", "--slurp", "repos/#{@repo}/issues/#{@pr}/comments")).flatten
    end

    def update_comment(id, body)
      run("gh", "api", "-X", "PATCH", "repos/#{@repo}/issues/comments/#{id}", "-f", "body=#{body}")
    end

    def comment(body)
      return @out.puts("[dry run] PR comment:\n#{body}") if @dry_run

      run("gh", "api", "repos/#{@repo}/issues/#{@pr}/comments", "-f", "body=#{body}")
    end

    private

    def run(*command)
      stdout, stderr, status = Open3.capture3(*command)
      raise "#{command.first(3).join(' ')} failed: #{stderr.strip}" unless status.success?

      stdout
    end
  end

  def trigger_body(threads, comment_id)
    threads.flat_map { |thread| comments(thread) }.find { |comment| comment["databaseId"] == comment_id }&.dig("body")
  end

  def threads_result(pull_request, comment_id: nil, trigger_body: nil, viewer: nil)
    threads = pull_request.dig("reviewThreads", "nodes").to_a
    options = trigger_body ? command_options(trigger_body) : { instructions: nil, resolve: false }
    {
      status: "ok", head: pull_request["headRefOid"], branch: pull_request["headRefName"],
      fork: pull_request["isCrossRepository"],
      threads: open_threads(threads, comment_id: comment_id, viewer: viewer).map { |thread| thread_summary(thread) },
      reviews: requested_changes(pull_request.dig("reviews", "nodes").to_a),
      **options
    }
  end

  def post(replies, commit:, verify:, client:, threads:, reviews: [], resolve: false, log: $stderr)
    threads_by_id = threads.to_h { |thread| [thread["id"], thread] }
    reviews_by_id = reviews.to_h { |review| [review["databaseId"], review] }
    unknown = replies.filter_map { |reply| reply["thread_id"] }.reject { |id| threads_by_id.key?(id) } +
              replies.filter_map { |reply| reply["review_id"] }.reject { |id| reviews_by_id.key?(id) }
    return { status: "error", message: "Unknown or resolved threads or reviews: #{unknown.join(', ')}. Nothing posted." } unless unknown.empty?

    resolved = []
    replies.each do |reply|
      next unless reply["thread_id"]

      if reply["decision"] == "fixed"
        client.react(comments(threads_by_id[reply["thread_id"]]).first["databaseId"])
      else
        client.reply(reply["thread_id"], reply_body(reply))
      end
      next unless resolve && reply["decision"] == "fixed"

      begin
        client.resolve(reply["thread_id"])
        resolved << reply["thread_id"]
      rescue RuntimeError => e
        log.puts("Could not resolve thread #{reply['thread_id']}: #{e.message}")
      end
    end
    client.comment(summary_body(replies, commit: commit, verify: verify, threads_by_id: threads_by_id, reviews_by_id: reviews_by_id))
    { status: "posted", replies: replies.size, resolved: resolved }
  end

  def cost_target(comments)
    summary = comments.reverse.find { |comment| comment["body"].to_s.include?(SUMMARY_MARKER) }
    summary unless summary.nil? || summary["body"].include?(PostReview::COST_MARKER)
  end

  def git(*args)
    stdout, status = Open3.capture2e("git", *args)
    [stdout.strip, status.success?]
  end

  def repo_name
    repo, = Open3.capture2e("gh", "repo", "view", "--json", "nameWithOwner", "--jq", ".nameWithOwner")
    repo = repo.strip
    raise "Run the script from the PR working tree. The current directory is not a GitHub repository." unless REPO_PATTERN.match?(repo)

    repo
  end

  def finish(result, exit_code)
    puts(JSON.generate(result))
    exit(exit_code)
  end
end

if $PROGRAM_NAME == __FILE__
  help = <<~HELP
    Usage: pr_threads.rb COMMAND --pr N [options]

    Reads and answers the review threads of a PR. Run it from the PR working tree.
    Each command prints one JSON line. On a failure, status is "error" and message gives the reason.

    Commands:
      threads   Print the open review threads, the reviews that request changes, and the trigger options.
                Skips resolved threads and threads that the last reply of this tool answered.
                The trigger comment is "/ai-fix [--resolve] [instructions]". The output has its
                instructions and resolve: true when it has --resolve.
                Options: --comment-id ID
      post      Add a rocket reaction to each fixed thread, reply to each declined thread and each question,
                and post a summary comment. The commit in the input must be on the PR branch.
                Options: --input FILE (required), --resolve, --dry-run
      cost      Add the cost, model, and time line to the latest summary comment.
                Options: --execution-file FILE (required), --dry-run
      exit      Write the exit of the run to a JSON file for the workflow: {"status", "message"}.
                Options: --file FILE (required), --status done|nothing|error (required), --message TEXT

    Options:
      --pr N                 The PR number. Required.
      --comment-id ID        The comment that started the run. A thread reply selects only its thread.
                             A PR comment gives the instructions.
      --input FILE           JSON: {"commit": SHA,
                               "replies": [{"thread_id" or "review_id", "decision", "body"}],
                               "verify": {"level", "checks": [{"name", "result", "note"}],
                                          "goals": [{"goal", "result", "evidence"}]}}.
                             decision is fixed, declined, or question. A check result is passed, failed,
                             or skipped. A goal result is proved, not proved, or failed.
      --execution-file FILE  The claude-code-action execution file.
      --resolve              Resolve each thread that has the decision fixed. Default: resolve no thread.
      --file FILE            The exit file.
      --status STATUS        done, nothing, or error.
      --message TEXT         The reason for the exit, in one sentence.
      --dry-run              Print what the command would post. Post nothing.
      -h, --help             Print this help.
  HELP
  command = ARGV.first&.start_with?("-") ? nil : ARGV.shift
  options = { dry_run: false }
  OptionParser.new do |parser|
    parser.on("-h", "--help") { puts(help) || exit(0) }
    parser.on("--pr N", Integer) { |value| options[:pr] = value }
    parser.on("--comment-id ID", Integer) { |value| options[:comment_id] = value }
    parser.on("--input FILE") { |value| options[:input] = value }
    parser.on("--execution-file FILE") { |value| options[:execution_file] = value }
    parser.on("--resolve") { options[:resolve] = true }
    parser.on("--file FILE") { |value| options[:file] = value }
    parser.on("--status STATUS") { |value| options[:status] = value }
    parser.on("--message TEXT") { |value| options[:message] = value }
    parser.on("--dry-run") { options[:dry_run] = true }
  end.parse!
  usage = "#{help.lines.first.strip}. Run pr_threads.rb --help for the commands."
  if command == "exit"
    begin
      PostReview.write_exit(options[:file], options[:status], options[:message])
      PrThreads.finish({ status: "ok", file: options[:file] }, 0)
    rescue RuntimeError, SystemCallError => e
      PrThreads.finish({ status: "error", message: e.message }, 2)
    end
  end

  required = { "threads" => nil, "post" => :input, "cost" => :execution_file }
  unless required.key?(command) && options[:pr] && (required[command].nil? || options[required[command]])
    PrThreads.finish({ status: "error", message: usage }, 2)
  end

  begin
    client = PrThreads::GitHubClient.new(repo: PrThreads.repo_name, pr: options[:pr], dry_run: options[:dry_run])

    if command == "cost"
      line = PostReview.cost_line(PostReview.load_execution(File.read(options[:execution_file])))
      summary_path = ENV.fetch("GITHUB_STEP_SUMMARY", nil)
      File.write(summary_path, "\n## AI fix cost\n\n#{line}\n", mode: "a") if summary_path
      PrThreads.finish({ status: "summary", line: line }, 0) if options[:dry_run]

      target = PrThreads.cost_target(client.issue_comments)
      PrThreads.finish({ status: "no_summary", line: line }, 0) unless target

      client.update_comment(target["id"], "#{target['body']}\n\n#{line}")
      PrThreads.finish({ status: "posted", line: line, comment_id: target["id"] }, 0)
    end

    pull_request = client.pull_request

    if command == "threads"
      head = pull_request["headRefOid"]
      _, contains_head = PrThreads.git("merge-base", "--is-ancestor", head, "HEAD")
      unless contains_head
        PrThreads.finish({ status: "error", message: "HEAD does not contain the PR head #{head}. Check out and pull #{pull_request['headRefName']}." }, 2)
      end
      if options[:comment_id]
        body = PrThreads.trigger_body(pull_request.dig("reviewThreads", "nodes").to_a, options[:comment_id]) ||
               client.issue_comment(options[:comment_id])&.dig("body")
      end
      PrThreads.finish(PrThreads.threads_result(pull_request, comment_id: options[:comment_id], trigger_body: body,
                                                              viewer: client.viewer), 0)
    end

    replies, commit, verify = PrThreads.load_input(File.read(options[:input]))
    if commit && !options[:dry_run]
      _, pushed = PrThreads.git("merge-base", "--is-ancestor", commit, pull_request["headRefOid"])
      PrThreads.finish({ status: "error", message: "Commit #{commit} is not on the PR branch. Push it first." }, 2) unless pushed
    end
    threads = pull_request.dig("reviewThreads", "nodes").to_a.reject { |thread| thread["isResolved"] }
    result = PrThreads.post(replies, commit: commit, verify: verify, client: client, threads: threads,
                                     reviews: pull_request.dig("reviews", "nodes").to_a, resolve: options[:resolve] == true)
    PrThreads.finish(result, result[:status] == "posted" ? 0 : 2)
  rescue RuntimeError, JSON::ParserError, KeyError => e
    PrThreads.finish({ status: "error", message: e.message }, 2)
  end
end
