#!/usr/bin/env ruby
# INTERNAL — two Jira-derived KRs for one person (token owner, or OKR_PERSON):
#
#   docs         "100% coverage technical documentation"
#                  = share of the person's Done dev tickets in the period that have
#                    documentation attached in Jira: an issue link of a configured
#                    type (default "Documents") OR a remote link to a Confluence page.
#                    Tickets with neither are reported as NOT DOCUMENTED.
#   staging_bugs "Number of bugs that leak to staging" (Y = P0/P1, Z = P2-P4)
#                  = Bug issues carrying a staging label, linked (link type "Defect")
#                    FROM one of the person's Done tickets, created in the period.
#                    Production bugs (TBB prod-issue etc.) are NOT counted.
#
# Both definitions live in okr-config.yml under jira.docs / jira.staging_bugs.
# Usage: ruby jira_extra.rb 2026-11 [--json]
require_relative 'common'
require 'json'

start_date, end_date = parse_range(ARGV)
me = my_display_name
dcfg = CONFIG.dig('jira', 'docs') || {}
scfg = CONFIG.dig('jira', 'staging_bugs') || {}

skip_types = Array(dcfg['exclude_issue_types'] || %w[Epic Sub-task])
doc_link_types = Array(dcfg['link_types'] || ['Documents']).map(&:downcase)
remote_re = Regexp.new(dcfg['remote_link_url_regex'] || '/wiki/|confluence', Regexp::IGNORECASE)
defect_types = Array(scfg['link_types'] || ['Defect']).map(&:downcase)
stg_labels = Array(scfg['labels'] || ['staging']).map(&:downcase)
bug_types = Array(scfg['issue_types'] || ['Bug']).map(&:downcase)
major = Array(scfg['major_priorities'] || ['Highest - P0', 'High - P1']).map(&:downcase)

jql = %(assignee = currentUser() AND statusCategory = Done AND resolved >= "#{start_date}" ) +
      %(AND resolved <= "#{end_date + 1}" AND issuetype not in (#{skip_types.map { |t| %("#{t}") }.join(', ')}))
progress 'Jira: your Done tickets in the period'
tickets = jira_search(jql, %w[summary issuetype issuelinks labels], true)
if tickets.nil?
  warn '[warn] could not query your Done tickets (check the Jira token)'
  exit 1
end

# --- docs: link type or Confluence remote link -------------------------------
def linked_keys(issue, types)
  (issue.dig('fields', 'issuelinks') || []).select { |l| types.include?(l.dig('type', 'name').to_s.downcase) }
    .map { |l| (l['outwardIssue'] || l['inwardIssue'])&.fetch('key', nil) }.compact
end

queue = Queue.new
tickets.each { |t| queue << t }
docs = {}
lock = Mutex.new
Array.new(8) do
  Thread.new do
    loop do
      t = (queue.pop(true) rescue nil)
      break if t.nil?
      by_link = linked_keys(t, doc_link_types)
      remote = []
      if by_link.empty?
        rl = http_get("#{JIRA_BASE}/rest/api/3/issue/#{t['key']}/remotelink", nil, true) || []
        remote = rl.map { |r| r.dig('object', 'url').to_s }.select { |u| u =~ remote_re }
      end
      lock.synchronize { docs[t['key']] = { by_link: by_link, remote: remote } }
    end
  end
end.each(&:join)

rows = tickets.map do |t|
  d = docs[t['key']]
  { key: t['key'], summary: t.dig('fields', 'summary'), type: t.dig('fields', 'issuetype', 'name'),
    url: "#{JIRA_SITE}/browse/#{t['key']}", documented: !(d[:by_link].empty? && d[:remote].empty?),
    via: d[:by_link].any? ? "link #{d[:by_link].join(',')}" : (d[:remote].first || nil) }
end
documented = rows.count { |r| r[:documented] }
docs_pct = rows.empty? ? nil : (documented * 100.0 / rows.size).round(1)

# --- staging bugs: Defect-linked Bugs with a staging label --------------------
keys = tickets.flat_map { |t| linked_keys(t, defect_types) }.uniq
bugs = []
keys.each_slice(50) do |slice|
  found = jira_search(%(key in (#{slice.join(',')})), %w[summary issuetype priority labels created status], true) || []
  bugs.concat(found)
end
stg = bugs.select do |b|
  f = b['fields']
  bug_types.include?(f.dig('issuetype', 'name').to_s.downcase) &&
    (f['labels'] || []).map(&:downcase).any? { |l| stg_labels.include?(l) } &&
    (c = (Date.parse(f['created']) rescue nil)) && c >= start_date && c <= end_date
end
# --- QA-found bugs assigned to the person (the rule that actually matches this Jira) ---
# ASSUMPTION (needs the owner's OK): a Bug assigned to the engineer and created in the
# period that carries a QA-found label (found by a test case, automation or exploratory
# testing) is a bug that leaked from development into QA/staging. Production bugs are
# excluded (project TBB / prod labels).
qa_labels = Array(scfg['qa_labels'] || %w[from_tc from_automation automation-found from_exploratory]).map(&:downcase)
exclude_projects = Array(scfg['exclude_projects'] || %w[TBB]).map(&:upcase)
exclude_labels = Array(scfg['exclude_labels'] || %w[prod-issue production]).map(&:downcase)
assigned = jira_search(%(issuetype in (#{bug_types.map { |t| %("#{t}") }.join(', ')}) AND assignee = currentUser() ) +
                       %(AND created >= "#{start_date}" AND created <= "#{end_date + 1}"),
                       %w[summary priority labels created status], true) || []
qa = assigned.select do |b|
  lab = (b.dig('fields', 'labels') || []).map(&:downcase)
  !exclude_projects.include?(b['key'].to_s[/\A[A-Z]+/]) && (lab & exclude_labels).empty? && !(lab & qa_labels).empty?
end
stg = (stg + qa).uniq { |b| b['key'] }
y = stg.count { |b| major.include?(b.dig('fields', 'priority', 'name').to_s.downcase) }
z = stg.size - y

if flag?(ARGV, 'json')
  puts JSON.pretty_generate(
    period: [start_date.to_s, end_date.to_s], person: me,
    docs: { tickets: rows.size, documented: documented, pct: docs_pct,
            rows: rows },
    staging_bugs: { defect_linked_candidates: bugs.size, assigned_bugs_total: assigned.size, qa_found: qa.size,
                    y_major: y, z_minor: z,
                    bugs: stg.map { |b| { key: b['key'], priority: b.dig('fields', 'priority', 'name'),
                                         labels: b.dig('fields', 'labels'), summary: b.dig('fields', 'summary').to_s[0, 90],
                                         url: "#{JIRA_SITE}/browse/#{b['key']}" } } },
    definitions: { docs: "link types #{doc_link_types.inspect} or remote link ~ #{remote_re.source}",
                   staging: "Bug + label #{stg_labels.inspect} + Defect link from your Done tickets, created in period" }
  )
  exit
end

puts "## Jira docs + staging bugs — #{start_date} to #{end_date} (#{me})"
puts
puts "### Documentation: #{documented}/#{rows.size} Done tickets documented (#{docs_pct || 'n/a'}%)"
rows.reject { |r| r[:documented] }.each { |r| puts "- NOT DOCUMENTED: [#{r[:key]}](#{r[:url]}) — #{r[:summary]}" }
puts
puts "### Staging bugs: Y(P0/P1)=#{y}, Z(P2-P4)=#{z}  (#{bugs.size} Defect-linked bug(s) examined)"
stg.each { |b| puts "- [#{b['key']}](#{JIRA_SITE}/browse/#{b['key']}) — #{b.dig('fields', 'priority', 'name')}" }
