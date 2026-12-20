#!/usr/bin/env ruby
# INTERNAL — STEP 1. Resolve the person named in cell B2 ONCE and save it, so no
# later script (or agent) repeats the lookup or re-reads the sheet.
#
# Usage: ruby user_context.rb "<name from B2>" --out=<dir>/user_context.json [--verbose]
# Output JSON: {name, jira_account_id, confluence_account_id, bitbucket_uuid,
#               bitbucket_display_name, name_matches_bitbucket, resolved_at}
# Exit 3 = no single exact active Jira match for the name; 4 = Jira token problem.
# Every other script reads it through OKR_USER_CONTEXT=<that file> (common.rb).
require 'json'
name = ARGV.reject { |a| a.start_with?('--') }.first.to_s.strip
out = ARGV.find { |a| a.start_with?('--out=') }&.split('=', 2)&.last
abort 'Usage: ruby user_context.rb "<name>" --out=FILE' if name.empty? || out.nil?
ENV['OKR_PERSON'] = name
ENV.delete('OKR_USER_CONTEXT')          # always resolve fresh here
require_relative 'common'

VERBOSE = ARGV.include?('--verbose')
def vlog(msg)
  warn "[user_context] #{msg}" if VERBOSE
end

vlog "looking up Jira account for B2 name"
prof = person_profile                  # exits 3/4 with a clear message on failure
vlog "jira account resolved (#{prof[:id][0, 6]}…)"

bb = nil
members = http_get("https://api.bitbucket.org/2.0/workspaces/#{BB_WORKSPACE}/members",
                   { pagelen: 100, fields: 'next,values.user.display_name,values.user.uuid' }, true)
if members
  page = members
  loop do
    hit = (page['values'] || []).map { |m| m['user'] }.compact.find { |u| u['display_name'].to_s.casecmp?(prof[:name]) }
    (bb = hit; break) if hit
    nxt = page['next'].to_s
    break if nxt.empty?
    page = http_get(nxt, nil, true) or break
  end
end
vlog bb ? 'bitbucket member found' : 'bitbucket member NOT found by display name (author matching uses the Jira display name)'

ctx = { name: prof[:name], jira_account_id: prof[:id], confluence_account_id: prof[:id],
        bitbucket_uuid: bb && bb['uuid'], bitbucket_display_name: bb && bb['display_name'],
        name_matches_bitbucket: !bb.nil?, resolved_at: Time.now.utc.iso8601 }
File.write(out, JSON.pretty_generate(ctx))
puts JSON.generate(ctx.reject { |k, _| k == :name })   # no name on stdout
