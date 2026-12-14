#!/usr/bin/env ruby

require "fileutils"
require "json"
require "open3"
require "optparse"
require "uri"

module PrTriage
  TRIAGE_MD = "TRIAGE.md"
  DOORS = %w[two_way one_way].freeze
  BLAST_RADII = %w[wide narrow].freeze
  CONFIDENCES = %w[high medium low].freeze
  MERGE_BRANCH = "(dev|develop|main|master|release|hotfix)"
  MERGE_TITLE = %r{\Amerge\s+((branch\s+['"]?|['"])#{MERGE_BRANCH}(?=[\s_/.'"-]|\d|\z)|
                   #{MERGE_BRANCH}(?=[\s_/.'"]|-?\d|\z))}ix
  LABEL_PREFIX = "triage/"
  LABELS = %w[safe check risky].freeze
  CHECK_NAME = "pr-triage"
  COMMENT_MARKER = "<!-- pr-triage -->"
  ACTIONS_BOT = "github-actions[bot]"
  ONE_WAY_REASON = "One-way door"
  WIDE_REASON = "Wide blast radius"
  SIZE_L_REASON = "The size is L."
  LOW_CONFIDENCE_REASON = "The judgment has low confidence."
  TABLE_REASONS = [ONE_WAY_REASON, WIDE_REASON, SIZE_L_REASON, LOW_CONFIDENCE_REASON].freeze
  RISKY_COLOR = "d93f0b"
  CHECK_COLOR = "fbca04"
  UNKNOWN_COLOR = "9f9f9f"
  LABEL_COLORS = { "safe" => "0e8a16", "check" => CHECK_COLOR, "risky" => RISKY_COLOR }.freeze
  DOOR_COLORS = { "two-way" => "0969da", "one-way" => RISKY_COLOR }.freeze
  SIZE_COLORS = { "XS" => "54aeff", "S" => "218bff", "M" => "0969da", "L" => CHECK_COLOR }.freeze
  NO_RESULT = { "size" => nil, "label" => "check", "reasons" => ["Triage failed: no result"],
                "door" => "unknown" }.freeze

  module_function

  def added_lines(files)
    files.sum { |file| file["additions"] }
  end

  def size(source, tests)
    return "XS" if source.empty? && tests.empty?

    total = added_lines(source)
    large_files = source.count { |file| file["additions"] >= 10 }
    return "L" if total >= 800 || large_files >= 10
    return "S" if total <= 99

    "M"
  end

  # Umbrella and merge PRs only collect PRs that get their own triage.
  def skip_reason(pull)
    return "The PR is a draft." if pull["draft"]
    return "The PR is an umbrella PR." if pull["title"].to_s.match?(/umbrella/i)

    "The PR merges a branch." if pull["title"].to_s.match?(MERGE_TITLE)
  end

  def measure(repo:, pr:, pull:, files:, triage_md:)
    skipped = skip_reason(pull)
    { "repo" => repo, "pr" => pr }.merge(pull.slice("title", "body", "head", "draft"))
                                  .merge(skipped ? { "skipped" => skipped } : {})
                                  .merge("triage_md_changed" => files.any? { |file| file.values_at("filename", "previous_filename").include?(TRIAGE_MD) },
                                         "triage_md" => triage_md, "files" => files)
  end

  def check_judgment(judgment, filenames)
    raise "The judgment is missing." unless judgment.is_a?(Hash) && !judgment.empty?

    %w[source tests].each do |key|
      raise "#{key} must be a list of file names." unless judgment[key].is_a?(Array)

      unknown = judgment[key] - filenames
      raise "#{key} has files that the PR does not change: #{unknown.join(', ')}." unless unknown.empty?
    end
    raise "mechanical_spread must be true or false." unless [true, false].include?(judgment["mechanical_spread"])
    { "door" => DOORS, "blast_radius" => BLAST_RADII, "confidence" => CONFIDENCES }.each do |key, values|
      raise "#{key} must be #{values.join(', ')}." unless values.include?(judgment[key])
    end
    %w[door_reason blast_reason].each do |key|
      raise "#{key} is missing." if judgment[key].to_s.strip.empty?
    end
    raise "blast_area is missing." if judgment["blast_radius"] == "wide" && judgment["blast_area"].to_s.strip.empty?
  end

  def label(risky, check)
    return "risky" unless risky.empty?
    return "check" unless check.empty?

    "safe"
  end

  def combine(measure, judgment)
    raise measure["error"] if measure["error"]
    return measure.slice("repo", "pr", "skipped") if measure["skipped"]

    files = measure["files"]
    check_judgment(judgment, files.map { |file| file["filename"] })
    source = files.select { |file| judgment["source"].include?(file["filename"]) && file["status"] != "removed" }
    tests = files.select { |file| judgment["tests"].include?(file["filename"]) }
    pr_size = size(source, tests)
    pr_size = "S" if judgment["mechanical_spread"] && %w[M L].include?(pr_size)

    risky = []
    risky << "#{ONE_WAY_REASON}: #{judgment['door_reason']}" if judgment["door"] == "one_way"
    risky << "#{WIDE_REASON} (#{judgment['blast_area']}): #{judgment['blast_reason']}" if judgment["blast_radius"] == "wide"
    check = []
    check << SIZE_L_REASON if pr_size == "L"
    check << LOW_CONFIDENCE_REASON if judgment["confidence"] == "low"
    check << "The PR changes #{TRIAGE_MD}." if measure["triage_md_changed"]

    { "repo" => measure["repo"], "pr" => measure["pr"], "size" => pr_size, "label" => label(risky, check),
      "reasons" => risky + check, "source_added_lines" => added_lines(source), "source_files" => source.size }
      .merge(judgment.slice("door", "door_reason", "blast_radius", "blast_area", "blast_reason", "mechanical_spread",
                      "confidence"))
  rescue RuntimeError => e
    { "repo" => measure["repo"], "pr" => measure["pr"], "size" => nil, "label" => "check",
      "reasons" => ["Triage failed: #{e.message}"], "door" => "unknown" }
  end

  def diff_from_files(files)
    raise "No diff is available: the files API gives no patch." if files.none? { |file| file["patch"] }

    files.map { |file| "--- #{file['filename']}\n#{file['patch'] || '(no patch: binary or too large)'}\n" }.join
  end

  def gh(*args)
    stdout, stderr, status = Open3.capture3("gh", *args)
    raise "gh #{args.first(2).join(' ')} failed: #{stderr.strip}" unless status.success?

    stdout
  end

  def files_api(repo, pr)
    gh("api", "--paginate", "repos/#{repo}/pulls/#{pr}/files", "--jq", ".[] | {filename, previous_filename, status, additions, deletions, patch}")
      .lines.map { |line| JSON.parse(line) }
  end

  def fetch_triage_md(repo, ref)
    stdout, stderr, status = Open3.capture3("gh", "api", "-H", "Accept: application/vnd.github.raw",
                                            "repos/#{repo}/contents/#{TRIAGE_MD}?ref=#{ref}")
    return stdout if status.success?
    return nil if stderr.include?("HTTP 404")

    raise "gh api #{TRIAGE_MD} failed: #{stderr.strip}"
  end

  # gh pr diff fails with HTTP 406 for a PR with more than 300 files. The files API still has each patch.
  def outputs(repo:, pr:, pull:, files:, triage_md:, pr_diff:)
    summary = files.map { |file| file.slice("filename", "previous_filename", "status", "additions", "deletions").compact }
    result = measure(repo: repo, pr: pr, pull: pull, files: summary, triage_md: triage_md)
    return [result, nil] if result["skipped"]

    [result, pr_diff || diff_from_files(files)]
  end

  # TRIAGE.md comes from the base branch, so a PR cannot change the rules that apply to itself.
  def fetch(repo, pr, out)
    pull = JSON.parse(gh("api", "repos/#{repo}/pulls/#{pr}", "--jq",
                         "{base: .base.ref, head: .head.sha, draft, title, body}"))
    pr_diff, _, status = Open3.capture3("gh", "pr", "diff", pr.to_s, "--repo", repo) unless skip_reason(pull)
    result, diff = outputs(repo: repo, pr: pr, pull: pull, files: files_api(repo, pr),
                           triage_md: fetch_triage_md(repo, pull["base"]), pr_diff: status&.success? ? pr_diff : nil)
    write(out, result, diff)
  end

  def write(out, result, diff)
    FileUtils.mkdir_p(out)
    File.write(File.join(out, "measure.json"), JSON.generate(result))
    diff_path = File.join(out, "diff.patch")
    diff ? File.write(diff_path, diff) : FileUtils.rm_f(diff_path)
    { "measure" => File.join(out, "measure.json"), "diff" => diff && diff_path }
  end

  def read_result(path)
    result = JSON.parse(File.read(path))
    result.is_a?(Hash) && (LABELS.include?(result["label"]) || result["skipped"]) ? result : NO_RESULT
  rescue SystemCallError, JSON::ParserError
    NO_RESULT
  end

  def check_title(result)
    parts = [result["label"], result["door"] == "unknown" ? "door unknown" : result["door"]&.tr("_", "-")]
    parts << "blast radius: #{result['blast_area']}" if result["blast_radius"] == "wide"
    parts << "size #{result['size'] || 'unknown'}"
    parts.compact.join(" · ")[0, 255]
  end

  def cell(text)
    text.to_s.gsub("|", "\\|").gsub(/\s*\n\s*/, " ")
  end

  def blast_radius(result)
    result["blast_radius"] == "wide" ? "wide (#{result['blast_area']})" : result["blast_radius"]
  end

  # The Door, Blast radius, Size, and Confidence rows already show their reasons. A Note row gives the others.
  def check_summary(result)
    size = result["size"] ? "#{result['size']}: #{result['source_added_lines']} added source lines " \
                            "in #{result['source_files']} files" : "unknown"
    rows = [["Door", result["door"]&.tr("_", "-"), result["door_reason"]],
            ["Blast radius", blast_radius(result), result["blast_reason"]],
            ["Size", size, nil], ["Confidence", result["confidence"], nil]]
    notes = result["reasons"].to_a.reject { |reason| reason.start_with?(*TABLE_REASONS) }
    rows << ["Note", "check", notes.join(" ")] unless notes.empty?
    table = rows.map { |name, value, reason| "| #{name} | #{cell(value || 'unknown')} | #{cell(reason)} |\n" }.join
    "| | Result | Reason |\n|---|---|---|\n#{table}"
  end

  def set_label(repo, pr, label, gh)
    wanted = "#{LABEL_PREFIX}#{label}"
    ours = LABELS.map { |name| "#{LABEL_PREFIX}#{name}" }
    triage_labels = gh.call(["api", "--paginate", "repos/#{repo}/issues/#{pr}/labels", "--jq", ".[].name"])
                      .lines.map(&:strip) & ours
    unless triage_labels.include?(wanted)
      gh.call(["api", "-X", "POST", "repos/#{repo}/issues/#{pr}/labels", "-f", "labels[]=#{wanted}"])
    end
    (triage_labels - [wanted]).each do |name|
      gh.call(["api", "-X", "DELETE", "repos/#{repo}/issues/#{pr}/labels/#{URI.encode_www_form_component(name)}"])
    end
  end

  def create_check_run(repo, head_sha, title, summary, gh)
    gh.call(["api", "-X", "POST", "repos/#{repo}/check-runs", "-f", "name=#{CHECK_NAME}", "-f", "head_sha=#{head_sha}",
             "-f", "status=completed", "-f", "conclusion=neutral", "-f", "output[title]=#{title}",
             "-f", "output[summary]=#{summary}"])
  end

  # shields.io reads "-" and "_" in a badge path as separators, so a literal one is doubled.
  def badge(text, color)
    path = URI.encode_www_form_component(text.gsub("-", "--").gsub("_", "__")).gsub("+", "%20")
    "![#{text.delete('[]')}](https://img.shields.io/badge/#{path}-#{color})"
  end

  def badges(result)
    door = result["door"].to_s.tr("_", "-")
    size = result["size"] || "unknown"
    list = [[result["label"], LABEL_COLORS[result["label"]]], [door, DOOR_COLORS.fetch(door, UNKNOWN_COLOR)]]
    list << ["blast radius: #{result['blast_area']}", RISKY_COLOR] if result["blast_radius"] == "wide"
    list << ["size #{size}", SIZE_COLORS.fetch(size, UNKNOWN_COLOR)]
    list << ["low confidence", CHECK_COLOR] if result["confidence"] == "low"
    list.map { |text, color| badge(text, color) }.join(" ")
  end

  def comment_body(result, summary, head_sha, check_run:)
    check_note = check_run ? " The #{CHECK_NAME} check run of each commit has the same result." : ""
    "#{COMMENT_MARKER}\n### #{badges(result)}\n\n#{summary}\n" \
      "Triage of `#{head_sha.to_s[0, 7]}`. Each triage updates this comment.#{check_note}\n"
  end

  # Workflow and App installation tokens cannot read GET /user. In GitHub Actions without --author,
  # the comment author is the built-in workflow bot.
  def comment_author(gh, env = ENV)
    return ACTIONS_BOT if env["GITHUB_ACTIONS"] == "true"

    gh.call(["api", "user", "--jq", ".login"]).strip
  end

  # Only a comment of the same author counts, so a copied marker in another person's comment is not edited.
  def upsert_comment(repo, pr, body, author, gh)
    ids = gh.call(["api", "--paginate", "repos/#{repo}/issues/#{pr}/comments", "--jq",
                   ".[] | select(.body | startswith(\"#{COMMENT_MARKER}\")) | [.id, .user.login] | @tsv"])
            .lines.map { |line| line.chomp.split("\t") }
            .select { |_, login| login == author }.map(&:first)
    if ids.empty?
      gh.call(["api", "-X", "POST", "repos/#{repo}/issues/#{pr}/comments", "-f", "body=#{body}"])
      "created"
    else
      gh.call(["api", "-X", "PATCH", "repos/#{repo}/issues/comments/#{ids.last}", "-f", "body=#{body}"])
      "updated"
    end
  end

  def publish(result, repo:, pr:, dry_run:, head_sha: nil, step_summary: nil, author: nil, gh: ->(args) { gh(*args) })
    return "Skipped: #{result['skipped']} No label, check run, or comment." if result["skipped"]

    title = check_title(result)
    summary = check_summary(result)
    report = "## #{title}\n\n#{summary}"
    File.write(step_summary, "#{report}\n", mode: "a") if step_summary
    return(step_summary ? "Dry run: the result is in the job summary." : report) if dry_run

    set_label(repo, pr, result["label"], gh)
    create_check_run(repo, head_sha, title, summary, gh) if head_sha
    commit = head_sha || gh.call(["api", "repos/#{repo}/pulls/#{pr}", "--jq", ".head.sha"]).strip
    comment = upsert_comment(repo, pr, comment_body(result, summary, commit, check_run: !head_sha.nil?),
                             author || comment_author(gh), gh)
    check_run = head_sha ? ", created the #{CHECK_NAME} check run," : ""
    "Labeled #{LABEL_PREFIX}#{result['label']}#{check_run} and #{comment} the triage comment: #{title}"
  end
end

if $PROGRAM_NAME == __FILE__
  help = <<~HELP
    Usage: triage.rb COMMAND [options]

    Finds the size, the door, the blast radius, and the label of a PR.

    Commands:
      fetch     Get the PR and write DIR/measure.json and DIR/diff.patch. Reads TRIAGE.md from the base
                branch. diff.patch comes from gh pr diff, or from the files API patches when that fails.
                A skipped PR (a draft, an umbrella PR, or a merge PR) gets "skipped" and no diff.patch.
                Options: --pr N (required), --repo OWNER/NAME, --out DIR (required)
                measure.json: {"repo", "pr", "title", "body", "head", "draft", "skipped", "triage_md_changed",
                               "triage_md",
                               "files": [{"filename", "previous_filename" (a rename only), "status",
                                          "additions", "deletions"}]}
                On a failure, measure.json is {"error"} and there is no diff.patch.
                Prints: {"measure", "diff"}: the paths it wrote.
      result    Combine measure.json and the judgment into the result.
                Options: --measure FILE (required), --judgment FILE (required), --out FILE (also write it there)
                The judgment: {"source": [file names], "tests": [file names], "mechanical_spread": bool,
                               "door": "two_way|one_way", "door_reason", "blast_radius": "wide|narrow",
                               "blast_area": "<area>|null", "blast_reason", "confidence": "high|medium|low"}
                Prints: {"repo", "pr", "size": "XS|S|M|L", "label": "risky|check|safe", "reasons", ...}.
                A skipped PR: {"repo", "pr", "skipped"}. On a failure, door is unknown and label is check.
      publish   Set the triage/<label> label on the PR, and remove the other triage/safe, triage/check,
                and triage/risky labels. With --head-sha, also create a completed pr-triage check run with
                a neutral conclusion. Only a GitHub App token, which includes the workflow GITHUB_TOKEN,
                can create a check run. Then create or update one PR comment that starts with
                <!-- pr-triage -->: shields.io badges, then the table. Only a comment of the --author is updated.
                The default author is github-actions[bot] in GitHub Actions, else the gh user. A missing
                or bad result file is a failed triage (label check). A skipped PR gets no label, no check
                run, and no comment.
                Options: --result FILE (required), --pr N (required), --repo OWNER/NAME (default:
                $GITHUB_REPOSITORY, else the repo of the current folder), --head-sha SHA, --author LOGIN,
                --dry-run (make no GitHub writes)
                Writes the check run title and summary to $GITHUB_STEP_SUMMARY when it is set. With
                --dry-run and no $GITHUB_STEP_SUMMARY, prints them. Exits 1 when a GitHub write fails.

    Options:
      -h, --help   Print this help.
  HELP
  command = ARGV.shift
  options = {}
  OptionParser.new do |parser|
    parser.on("-h", "--help") { puts(help) || exit(0) }
    parser.on("--pr N", Integer) { |value| options[:pr] = value }
    parser.on("--repo REPO") { |value| options[:repo] = value }
    parser.on("--out DIR") { |value| options[:out] = value }
    parser.on("--measure FILE") { |value| options[:measure] = value }
    parser.on("--judgment FILE") { |value| options[:judgment] = value }
    parser.on("--result FILE") { |value| options[:result] = value }
    parser.on("--head-sha SHA") { |value| options[:head_sha] = value }
    parser.on("--author LOGIN") { |value| options[:author] = value }
    parser.on("--dry-run") { options[:dry_run] = true }
  end.parse!

  case command
  when "fetch"
    abort(help) unless options[:pr] && options[:out]
    begin
      repo = options[:repo] || PrTriage.gh("repo", "view", "--json", "nameWithOwner", "--jq", ".nameWithOwner").strip
      puts JSON.generate(PrTriage.fetch(repo, options[:pr], options[:out]))
    rescue RuntimeError, JSON::ParserError => e
      puts JSON.generate(PrTriage.write(options[:out], { "error" => e.message }, nil))
    end
  when "result"
    abort(help) unless options[:measure] && options[:judgment]
    measure, judgment = [options[:measure], options[:judgment]].map do |path|
      JSON.parse(File.read(path))
    rescue SystemCallError, JSON::ParserError => e
      { "error" => "Cannot read #{path}: #{e.message}" }
    end
    measure = measure.merge("error" => judgment["error"]) if judgment.is_a?(Hash) && judgment["error"]
    result = JSON.generate(PrTriage.combine(measure, judgment))
    File.write(options[:out], result) if options[:out]
    puts result
  when "publish"
    abort(help) unless options[:result] && options[:pr]
    begin
      repo = options[:repo] || ENV.fetch("GITHUB_REPOSITORY", nil) ||
             PrTriage.gh("repo", "view", "--json", "nameWithOwner", "--jq", ".nameWithOwner").strip
      puts PrTriage.publish(PrTriage.read_result(options[:result]), repo: repo, pr: options[:pr],
                            head_sha: options[:head_sha], dry_run: options[:dry_run] || false,
                            step_summary: ENV["GITHUB_STEP_SUMMARY"], author: options[:author])
    rescue RuntimeError => e
      abort("Publish failed: #{e.message}")
    end
  else
    abort(help)
  end
end
