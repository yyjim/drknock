#!/usr/bin/env ruby

require "json"
require "open3"
require "optparse"

module TriageLabels
  LABELS = [
    { "name" => "triage/safe", "color" => "0E8A16",
      "description" => "AI triage: two-way change with a narrow blast radius. A human review is optional." },
    { "name" => "triage/check", "color" => "FBCA04",
      "description" => "AI triage: a human must review. Large change, low confidence, or a failed triage." },
    { "name" => "triage/risky", "color" => "D93F0B",
      "description" => "AI triage: one-way change or a wide blast radius. Review with care, for example on a device." }
  ].freeze

  module_function

  def gh(args)
    stdout, stderr, status = Open3.capture3("gh", *args)
    raise "gh #{args.first(2).join(' ')} failed: #{stderr.strip}" unless status.success?

    stdout
  end

  def create_args(repo, label)
    ["label", "create", label["name"], "--repo", repo, "--color", label["color"],
     "--description", label["description"], "--force"]
  end

  def run(repo, dry_run:, gh: method(:gh))
    existing = gh.call(["label", "list", "--repo", repo, "--limit", "1000", "--json", "name", "--jq", ".[].name"])
                 .lines.map(&:strip)
    labels = LABELS.map do |label|
      action = existing.include?(label["name"]) ? "update" : "create"
      gh.call(create_args(repo, label)) unless dry_run
      { "name" => label["name"], "action" => dry_run ? action : "#{action}d" }
    end
    { "repo" => repo, "dry_run" => dry_run, "labels" => labels }
  end
end

if $PROGRAM_NAME == __FILE__
  help = <<~HELP
    Usage: triage_labels.rb [--repo OWNER/NAME] [--dry-run]

    Creates or updates the triage/safe, triage/check, and triage/risky labels with gh label create --force.
    Prints one JSON object: {"repo", "dry_run", "labels": [{"name", "action"}]}. action is created or updated,
    or create or update with --dry-run. On a failure: {"error"} and exit 1.

    Options:
      --repo OWNER/NAME   The repo. Default: the repo of the current folder.
      --dry-run           Read the labels that exist and print the plan. Change nothing.
      -h, --help          Print this help.
  HELP
  options = { dry_run: false }
  OptionParser.new do |parser|
    parser.on("-h", "--help") { puts(help) || exit(0) }
    parser.on("--repo REPO") { |value| options[:repo] = value }
    parser.on("--dry-run") { options[:dry_run] = true }
  end.parse!

  begin
    repo = options[:repo] || TriageLabels.gh(%w[repo view --json nameWithOwner --jq .nameWithOwner]).strip
    puts JSON.generate(TriageLabels.run(repo, dry_run: options[:dry_run]))
  rescue RuntimeError => e
    puts JSON.generate({ "error" => e.message })
    exit 1
  end
end
