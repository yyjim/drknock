#!/usr/bin/env ruby

require "date"
require "fileutils"
require "json"
require "open3"
require "optparse"
require "tmpdir"
require_relative "../../review-fix/scripts/post_review"

module OpenPR
  LABEL = "refine-rules"
  BRANCH_PREFIX = "refine-rules/"
  SOURCE_LIMIT = 2
  ACTIONS = %w[add update remove].freeze
  FOOTER = "Undo each change that you do not want before the merge, or in a later PR. refine-rules does not propose an undone change again."

  module_function

  def pr_number(url)
    url[%r{/pull/(\d+)}, 1]
  end

  def link(url)
    number = pr_number(url)
    "[#{number ? "##{number}" : 'thread'}](#{url})"
  end

  def evidence(change)
    count = change["prs"].to_a.uniq.length
    return "" if count.zero?

    links = change["sources"].to_a.uniq { |url| pr_number(url) || url }.first(SOURCE_LIMIT).map { |url| link(url) }
    text = " #{count} #{count == 1 ? 'PR' : 'PRs'}"
    links.empty? ? text : "#{text}: #{links.join(', ')}"
  end

  def entry(change, show_text: false)
    marker = "<!-- refine-rules: #{change['action']} | #{change['file']} | #{change['name']} -->"
    line = if change["action"] == "add"
             "- **#{change['name']}** (`#{change['file']}`),#{evidence(change)}"
           else
             reason = change["reason"].to_s.empty? ? "" : " #{change['reason']}"
             "- #{change['action'].capitalize} **#{change['name']}** (`#{change['file']}`).#{reason}#{evidence(change)}"
           end
    text = change["text"].to_s.strip
    line += "\n#{text.lines.map { |row| "  > #{row.rstrip}" }.join("\n")}" if show_text && !text.empty?
    "#{marker}\n#{line}"
  end

  def body(decisions, show_text: false)
    changes = decisions["changes"].to_a
    raise "no change to make" if changes.empty?

    unknown = changes.map { |change| change["action"] }.uniq - ACTIONS
    raise "unknown action: #{unknown.join(', ')}. Use #{ACTIONS.join(', ')}." unless unknown.empty?

    added, changed = changes.partition { |change| change["action"] == "add" }
    busy = decisions["most_discussed"].to_a.map { |pr| "- [##{pr['number']}](#{pr['url']}): #{pr['human_comments']} human comments" }
    stats = decisions["stats"].to_h.map { |key, value| "#{key}: #{value}" }.join(", ")
    sections = []
    sections << "## Rules added\n\n#{added.map { |change| entry(change, show_text: show_text) }.join("\n")}" unless added.empty?
    sections << "## Rules changed\n\n#{changed.map { |change| entry(change, show_text: show_text) }.join("\n")}" unless changed.empty?
    sections << "## Most discussed PRs\n\n#{busy.join("\n")}" unless busy.empty?
    sections << "## Stats\n\n#{stats}" unless stats.empty?
    sections << FOOTER
    "#{sections.join("\n\n")}\n"
  end

  def only_additions?(decisions)
    decisions["changes"].to_a.all? { |change| change["action"] == "add" }
  end

  def skipped(decisions)
    lines = decisions["skipped"].to_a.map { |item| "- **#{item['name']}**: #{item['reason']}" }
    lines.empty? ? "" : "## Skipped\n\n#{lines.join("\n")}\n"
  end

  def write_summary(text)
    path = ENV["GITHUB_STEP_SUMMARY"]
    File.write(path, "#{text}\n", mode: "a") if path && !path.empty?
  end

  def sh(*args, chdir: Dir.pwd, allow_failure: false)
    out, err, status = Open3.capture3(*args, chdir: chdir)
    raise "#{args.first(3).join(' ')} failed: #{err.strip}" unless status.success? || allow_failure

    [out.strip, status.success?]
  end

  def branch_taken?(name)
    remote, = sh("git", "ls-remote", "--heads", "origin", "refs/heads/#{name}")
    _, local = sh("git", "rev-parse", "--verify", "--quiet", "refs/heads/#{name}", allow_failure: true)
    !remote.empty? || local
  end

  def branch_name(date)
    base = "#{BRANCH_PREFIX}#{date.iso8601}"
    (1..).lazy.map { |n| n == 1 ? base : "#{base}-#{n}" }.find { |name| !branch_taken?(name) }
  end

  def files_in(dir)
    Dir.glob("**/*", File::FNM_DOTMATCH, base: dir).select { |path| File.file?(File.join(dir, path)) }.sort
  end

  def open_pr(ref:, dir:, title:, body:, date: Date.today)
    files = files_in(dir)
    raise "#{dir} has no files" if files.empty?

    base = ref.delete_prefix("origin/")
    name = branch_name(date)
    worktree = Dir.mktmpdir("refine-rules-")
    pushed = false
    url = nil
    begin
      sh("git", "worktree", "add", "--no-track", "-b", name, worktree, ref)
      files.each do |path|
        FileUtils.mkdir_p(File.dirname(File.join(worktree, path)))
        FileUtils.cp(File.join(dir, path), File.join(worktree, path))
      end
      sh("git", "add", "--", *files, chdir: worktree)
      _, unchanged = sh("git", "diff", "--cached", "--quiet", chdir: worktree, allow_failure: true)
      raise "the files in #{dir} make no change to #{ref}" if unchanged

      sh("git", "commit", "-m", title, chdir: worktree)
      sh("gh", "label", "create", LABEL, "--color", "0E8A16", "--force")
      sh("git", "push", "-u", "origin", name, chdir: worktree)
      pushed = true
      url, = sh("gh", "pr", "create", "--base", base, "--head", name, "--label", LABEL, "--title", title, "--body", body)
    ensure
      sh("git", "push", "origin", "--delete", name, allow_failure: true) if pushed && url.nil?
      sh("git", "worktree", "remove", "--force", worktree, allow_failure: true)
      FileUtils.rm_rf(worktree)
      sh("git", "branch", "-D", name, allow_failure: true) if url.nil?
    end
    { "status" => "ok", "branch" => name, "url" => url, "files" => files }
  end

  def add_cost(execution_file, dry_run: false)
    line = PostReview.cost_line(PostReview.load_execution(File.read(execution_file)))
    write_summary("## Cost\n\n#{line}")
    return { "status" => "ok", "line" => line } if dry_run

    pr = JSON.parse(sh("gh", "pr", "list", "--label", LABEL, "--state", "open", "--json", "number,body", "--limit", "1").first).first
    return { "status" => "no_pr", "line" => line } unless pr

    sh("gh", "pr", "edit", pr["number"].to_s, "--body", "#{pr['body'].to_s.rstrip}\n\n## Cost\n\n#{line}\n")
    { "status" => "ok", "line" => line, "pr" => pr["number"] }
  end

  def run(argv, out: $stdout)
    options = {}
    OptionParser.new do |opts|
      opts.banner = "Usage: open_pr.rb --decisions FILE [--dry-run | --ref REF --dir DIR --title TITLE] | --cost EXECUTION_FILE [--dry-run]"
      opts.on("--decisions FILE") { |value| options[:decisions] = value }
      opts.on("--ref REF") { |value| options[:ref] = value }
      opts.on("--dir DIR") { |value| options[:dir] = value }
      opts.on("--title TITLE") { |value| options[:title] = value }
      opts.on("--dry-run") { options[:dry_run] = true }
      opts.on("--cost FILE") { |value| options[:cost] = value }
    end.parse!(argv)
    if options[:cost]
      out.puts JSON.generate(add_cost(options[:cost], dry_run: options[:dry_run]))
      return 0
    end

    required = options[:dry_run] ? %i[decisions] : %i[decisions ref dir title]
    missing = required.reject { |key| options[key] }
    raise "missing: #{missing.map { |key| "--#{key}" }.join(', ')}" unless missing.empty?

    decisions = JSON.parse(File.read(options[:decisions]))
    if options[:dry_run]
      text = body(decisions, show_text: true)
      write_summary("# Refine rules (dry run)\n\n#{text}\n#{skipped(decisions)}")
      out.puts JSON.generate({ "status" => "ok", "body" => text })
    else
      text = body(decisions)
      result = open_pr(ref: options[:ref], dir: options[:dir], title: options[:title], body: text)
      result["only_additions"] = only_additions?(decisions)
      write_summary("# Refine rules\n\n#{result['url']}\n\n#{text}\n#{skipped(decisions)}")
      out.puts JSON.generate(result)
    end
    0
  rescue StandardError => e
    out.puts JSON.generate({ "status" => "error", "message" => e.message })
    1
  end
end

exit OpenPR.run(ARGV) if $PROGRAM_NAME == __FILE__
