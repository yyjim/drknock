#!/usr/bin/env ruby

require "date"
require "fileutils"
require "json"
require "open3"
require "optparse"

module CollectThreads
  LABEL = "refine-rules"
  BRANCH_PREFIX = "refine-rules/"
  BODY_LIMIT = 1500
  THREAD_LIMIT = 100
  COMMENT_LIMIT = 50
  BADGE_PATTERN = /!\[(P[0-3]) Badge\]/
  LISTED_FINDING = /\A- `[^`]+:\d*`/
  REVIEW_LIMIT = 50
  AGENT_MARKERS = ["<!-- review-fix-finding -->", "<!-- review-fix-review -->", "<!-- ai-fix-reply -->",
                   "<!-- ai-fix-summary -->"].freeze
  GROUP_PRS = 20
  GROUP_BYTES = 60_000
  THREADS_QUERY = <<~GRAPHQL
    query($search: String!, $endCursor: String) {
      search(query: $search, type: ISSUE, first: 20, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes {
          ... on PullRequest {
            number title url merged headRefName
            author { login }
            labels(first: 20) { nodes { name } }
            reviews(last: #{REVIEW_LIMIT}) { totalCount nodes { body author { login __typename } } }
            reviewThreads(last: #{THREAD_LIMIT}) {
              totalCount
              nodes {
                isResolved isOutdated path line
                comments(first: #{COMMENT_LIMIT}) {
                  totalCount
                  nodes { body url author { login __typename } }
                }
              }
            }
          }
        }
      }
    }
  GRAPHQL
  module_function

  def gh(*args)
    out, err, status = Open3.capture3("gh", *args)
    raise "gh #{args.first(2).join(' ')} failed: #{err.strip}" unless status.success?

    out
  end

  def search(query)
    pages = JSON.parse(gh("api", "graphql", "--paginate", "--slurp", "-f", "query=#{THREADS_QUERY}", "-f", "search=#{query}"))
    pages.flat_map { |page| page.dig("data", "search", "nodes").to_a.compact.reject(&:empty?) }
  end

  def history(repo)
    JSON.parse(gh("pr", "list", "--repo", repo, "--state", "closed", "--search", "label:#{LABEL}",
                  "--json", "number,url,state,body", "--limit", "1000"))
  end

  def refine_rules_pr?(pr)
    pr["headRefName"].to_s.start_with?(BRANCH_PREFIX) ||
      pr.dig("labels", "nodes").to_a.any? { |label| label["name"] == LABEL }
  end

  def bot?(author, body = nil)
    author.to_h["__typename"] == "Bot" || AGENT_MARKERS.any? { |marker| body.to_s.include?(marker) }
  end

  def clean(body)
    text = body.to_s.gsub(/<!--.*?-->/m, "").gsub(/<details>.*?<\/details>/m, "")
    text = text.gsub(/!\[[^\]]*\]\([^)]*\)/, "").gsub(%r{</?sub>}, "").strip
    text.length > BODY_LIMIT ? "#{text[0, BODY_LIMIT]}…" : text
  end

  def severity(body)
    body.to_s[BADGE_PATTERN, 1]
  end

  def comment_summary(comment)
    author = comment["author"]
    { "author" => author.to_h["login"], "bot" => bot?(author, comment["body"]), "severity" => severity(comment["body"]),
      "body" => clean(comment["body"]) }.compact
  end

  def discussed(thread, comments)
    return nil if comments.length == 1 && !thread["isResolved"]

    {
      "path" => thread["path"],
      "line" => thread["line"],
      "resolved" => thread["isResolved"],
      "outdated" => thread["isOutdated"],
      "url" => comments.first["url"],
      "truncated" => thread.dig("comments", "totalCount").to_i > comments.length,
      "comments" => comments.map { |comment| comment_summary(comment) }
    }
  end

  def bot_finding(thread, root)
    { "author" => root.dig("author", "login"), "path" => thread["path"], "line" => thread["line"],
      "severity" => severity(root["body"]), "resolved" => thread["isResolved"], "outdated" => thread["isOutdated"],
      "title" => clean(root["body"]).lines.first.to_s.strip }.compact
  end

  def review_findings(pr)
    pr.dig("reviews", "nodes").to_a.select { |review| bot?(review["author"], review["body"]) }.flat_map do |review|
      review["body"].to_s.lines.map(&:strip).grep(LISTED_FINDING).map do |line|
        { "author" => review.dig("author", "login"), "severity" => severity(line), "finding" => clean(line).squeeze(" ") }.compact
      end
    end
  end

  def truncated?(pr, connection)
    pr.dig(connection, "totalCount").to_i > pr.dig(connection, "nodes").to_a.length
  end

  def threads_report(prs)
    reviewed = prs.reject { |pr| refine_rules_pr?(pr) }.filter_map do |pr|
      threads = []
      bot_findings = []
      pr.dig("reviewThreads", "nodes").to_a.each do |thread|
        comments = thread.dig("comments", "nodes").to_a
        next if comments.empty?

        if comments.length == 1 && bot?(comments.first["author"], comments.first["body"])
          bot_findings << bot_finding(thread, comments.first)
        elsif (summary = discussed(thread, comments))
          threads << summary
        end
      end
      next if threads.empty?

      human_comments = threads.sum { |thread| thread["comments"].count { |comment| !comment["bot"] } }
      { "number" => pr["number"], "title" => pr["title"], "url" => pr["url"], "author" => pr.dig("author", "login"),
        "merged" => pr["merged"], "human_comments" => human_comments, "threads_truncated" => truncated?(pr, "reviewThreads"),
        "reviews_truncated" => truncated?(pr, "reviews"), "threads" => threads, "bot_findings" => bot_findings,
        "bot_review_findings" => review_findings(pr) }
    end
    reviewed = reviewed.sort_by { |pr| [-pr["human_comments"], pr["number"]] }
    { "status" => "ok", "pr_count" => prs.count { |pr| !refine_rules_pr?(pr) }, "prs" => reviewed }
  end

  def groups(prs)
    prs.each_with_object([]) do |pr, result|
      size = JSON.generate(pr).bytesize
      current = result.last
      if current && current[:prs].length < GROUP_PRS && current[:bytes] + size <= GROUP_BYTES
        current[:prs] << pr
        current[:bytes] += size
      else
        result << { prs: [pr], bytes: size }
      end
    end.map { |group| group[:prs] }
  end

  def write_groups(prs, dir)
    FileUtils.mkdir_p(dir)
    groups(prs).each_with_index.map do |group, index|
      path = File.join(dir, "group-#{index + 1}.json")
      File.write(path, JSON.generate({ "prs" => group }))
      path
    end
  end

  def history_report(prs)
    past = prs.map { |pr| { "number" => pr["number"], "url" => pr["url"], "merged" => pr["state"] == "MERGED", "body" => pr["body"].to_s } }
    { "status" => "ok", "prs" => past }
  end

  def run(argv, out: $stdout)
    command = argv.shift
    options = { days: 30 }
    OptionParser.new do |opts|
      opts.banner = "Usage: collect_threads.rb threads|history --repo OWNER/NAME [--days N] [--groups DIR]"
      opts.on("--repo REPO") { |value| options[:repo] = value }
      opts.on("--days N", Integer) { |value| options[:days] = value }
      opts.on("--groups DIR") { |value| options[:groups] = value }
    end.parse!(argv)
    raise "--repo is required" unless options[:repo]

    report =
      case command
      when "threads"
        since = (Date.today - options[:days]).iso8601
        report = threads_report(search("repo:#{options[:repo]} is:pr is:closed closed:>=#{since}"))
        report["groups"] = write_groups(report["prs"], options[:groups]) if options[:groups]
        report
      when "history"
        history_report(history(options[:repo]))
      else
        raise "unknown command: #{command.inspect}. Use threads or history."
      end
    out.puts JSON.generate(report)
    0
  rescue StandardError => e
    out.puts JSON.generate({ "status" => "error", "message" => e.message })
    1
  end
end

exit CollectThreads.run(ARGV) if $PROGRAM_NAME == __FILE__
