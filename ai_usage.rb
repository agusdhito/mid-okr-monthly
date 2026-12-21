#!/usr/bin/env ruby
# INTERNAL - the two AI-usage KRs for one person (token owner, or OKR_PERSON).
#
#  ai_sdlc  "Apply AI-assisted reviews across the SDLC (PRD, RFC, estimation, PR, test
#            design) ... used in >=70% of PRDs, RFCs, estimations and PRs"
#            MEASURABLE TODAY: PRs. Share of the person's merged PRs (created in the period)
#            that carry an AI-review comment (config ai_usage.review_comment_regex, default
#            matches "Reviewed by Claude ...", "Automated review", "AI-assisted review").
#            NOT measurable: PRD / RFC / estimation / test-design reviews leave no record in
#            Jira, Confluence or Bitbucket, so they are reported as not covered, never guessed.
#  ai_rca   "Contribute to RCA with AI-assisted analysis documented"
#            RCA items the person authored/edited in the period: Confluence pages whose title
#            matches ai_usage.rca_title_regex, plus Jira issues linked "Post-Incident Reviews"
#            or labelled rca. An RCA page counts as AI-assisted when its body mentions an AI
#            tool (ai_usage.ai_text_regex). A page counts in a month only if the person
#            authored a version of it in that month; Jira items only if created in it.
#            No RCA found = "No RCA in period" (scored 100%).
#
# Usage: ruby ai_usage.rb <start> <end> [--repos=a,b] [--rca-only] [--json]
require_relative 'common'
require 'json'

start_date, end_date = parse_range(ARGV)
me = my_display_name
cfg = CONFIG['ai_usage'] || {}
review_re = Regexp.new(cfg['review_comment_regex'] || 'Reviewed by Claude|Automated review|AI[- ]assisted review|Copilot (code )?review', Regexp::IGNORECASE)
rca_title_re = Regexp.new(cfg['rca_title_regex'] || 'RCA|post-?mortem|post-?incident|incident review', Regexp::IGNORECASE)
ai_text_re = Regexp.new(cfg['ai_text_regex'] || 'AI-assisted|AI assisted|\\bClaude\\b|\\bCopilot\\b|\\bChatGPT\\b|\\bGemini\\b|\\bLLM\\b', Regexp::IGNORECASE)
repos = flag_value(ARGV, 'repos')&.split(',') || CONFIG.dig('bitbucket', 'copilot_repos') || []

# --- PRs ----------------------------------------------------------------------
prs = []
RCA_ONLY = flag?(ARGV, 'rca-only')   # --rca-only: skip the PR scan (row 25 re-runs)
(RCA_ONLY ? [] : repos).each do |repo|
  progress "ai_usage: merged PRs in #{repo}"
  q = %(state="MERGED" AND created_on>="#{start_date}T00:00:00+00:00" AND created_on<"#{end_date + 1}T00:00:00+00:00")
  bitbucket_each("https://api.bitbucket.org/2.0/repositories/#{BB_WORKSPACE}/#{repo}/pullrequests",
                 { q: q, pagelen: 50, fields: 'next,values.id,values.title,values.author.display_name,values.links.html.href' }) do |pr|
    next unless pr.dig('author', 'display_name') == me
    prs << { repo: repo, id: pr['id'], url: pr.dig('links', 'html', 'href'), title: pr['title'].to_s }
  end
end
progress "ai_usage: checking review comments on #{prs.size} PR(s)"
queue = Queue.new
prs.each { |p| queue << p }
Array.new(4) do
  Thread.new do
    loop do
      p = (queue.pop(true) rescue nil)
      break if p.nil?
      hit = false
      bitbucket_each("https://api.bitbucket.org/2.0/repositories/#{BB_WORKSPACE}/#{p[:repo]}/pullrequests/#{p[:id]}/comments",
                     { pagelen: 50, fields: 'next,values.content.raw,values.deleted' }) do |c|
        hit = true if !c['deleted'] && c.dig('content', 'raw').to_s =~ review_re
      end
      p[:ai_review] = hit
    end
  end
end.each(&:join)
with_ai = prs.count { |p| p[:ai_review] }

# --- RCA ------------------------------------------------------------------------
rca_items = []
conf_ok = true
pages = confluence_pages_v2(start_date, end_date, deep: true)
if pages.nil?
  conf_ok = false
else
  window = (start_date..end_date)
  pages.select { |pg| pg[:title].to_s =~ rca_title_re }.each do |pg|
    # Count a page only in the month(s) the person actually created/edited it. The page
    # list also returns pages they created long ago (or edited after end_date); without
    # this check the same RCA pages repeat in every month and "No RCA" never applies.
    vers = pg[:versions] || confluence_versions_v2(pg[:id])
    next unless vers.any? { |v| v[:author_id] == pg[:my_id] && v[:at] && window.cover?(v[:at].to_date) }
    body = http_get("#{CONFLUENCE_BASE}/api/v2/pages/#{pg[:id]}", { 'body-format' => 'storage' }, true)
    text = body ? body.dig('body', 'storage', 'value').to_s : ''
    rca_items << { source: 'confluence', title: pg[:title], url: pg[:url], ai: !(text =~ ai_text_re).nil?, body_read: !body.nil? }
  end
end
jira_rca = jira_search(%((issueLinkType = "Post-Incident Reviews" OR labels in (rca, RCA, post-incident-review)) AND ) +
                       %((assignee = currentUser() OR reporter = currentUser()) AND created >= "#{start_date}" AND created < "#{end_date + 1}"),
                       %w[summary], true)
jira_ok = !jira_rca.nil?
(jira_rca || []).each { |i| rca_items << { source: 'jira', title: i.dig('fields', 'summary'), url: "#{JIRA_SITE}/browse/#{i['key']}", ai: nil } }

out = {
  period: [start_date.to_s, end_date.to_s], person: me, repos: repos,
  ai_sdlc: { pr_total: prs.size, pr_with_ai_review: with_ai,
             pct: prs.empty? ? nil : (with_ai * 100.0 / prs.size).round(1),
             not_covered: 'PRD, RFC, estimation and test-design reviews are not recorded anywhere readable',
             prs: prs.map { |p| { url: p[:url], ai_review: p[:ai_review] } } },
  ai_rca: { checked: { confluence: conf_ok, jira: jira_ok }, count: rca_items.size,
            ai_assisted: rca_items.count { |r| r[:ai] }, items: rca_items }
}
if flag?(ARGV, 'json')
  puts JSON.pretty_generate(out)
  exit
end
puts "## AI usage #{start_date}..#{end_date}"
puts "- PRs with an AI review comment: #{with_ai}/#{prs.size} (#{out[:ai_sdlc][:pct] || 'n/a'}%)"
puts "- RCA items: #{rca_items.size} (AI-assisted: #{out[:ai_rca][:ai_assisted]}); confluence check #{conf_ok ? 'ok' : 'FAILED'}, jira check #{jira_ok ? 'ok' : 'FAILED'}"
