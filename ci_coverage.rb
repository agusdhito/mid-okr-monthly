#!/usr/bin/env ruby
# INTERNAL - code coverage for ANY past month, read from Bitbucket Pipelines logs.
#
# For each repo, takes the LAST successful pipeline inside the period that has a
# coverage step (default step name /coverage/i), downloads that step's log and reads
# the coverage summary the test runner printed:
#   vitest/jest/istanbul : `All files | % Stmts | % Branch | % Funcs | % Lines |`
#   go                   : `total: (statements) N%`
# No local checkout, no `pnpm install`, no test run - and it works retroactively,
# which a local run never can.
#
# Usage: ruby ci_coverage.rb <start> <end> [--repos=a,b] [--json]
# Config: coverage.repos (default bitbucket.copilot_repos), coverage.exclude,
#         coverage.ci_step_regex, coverage.ci_max_candidates
require_relative 'common'
require 'json'
require 'fileutils'

start_date, end_date = parse_range(ARGV)
cfg = CONFIG['coverage'] || {}
repos = flag_value(ARGV, 'repos')&.split(',') || cfg['repos'] || CONFIG.dig('bitbucket', 'copilot_repos') || []
repos -= Array(cfg['exclude'])
step_re = Regexp.new(cfg['ci_step_regex'] || 'coverage', Regexp::IGNORECASE)
max_try = (cfg['ci_max_candidates'] || 12).to_i
cache_dir = ENV['OKR_HTTP_CACHE'].to_s

def enc(url)
  url.to_s.gsub('{', '%7B').gsub('}', '%7D')   # pipeline uuids are {braced}
end

def parse_summary(text)
  txt = text.gsub(/\e\[[\d;]*m/, '')
  if (row = txt.lines.grep(/^\s*All files\s*\|/).last)
    n = row.split('|').map(&:strip)
    return { stmts: n[1].to_f, branch: n[2].to_f, funcs: n[3].to_f, lines: n[4].to_f, basis: 'All files (istanbul/vitest)' }
  end
  if (m = txt.scan(/total:\s+\(statements\)\s+([\d.]+)%/).last)
    return { stmts: m[0].to_f, basis: 'go total' }
  end
  nil
end

# Successful pipelines created in the window, newest first (pages are cached for the run).
def pipelines_in(repo, start_date, end_date)
  base = "https://api.bitbucket.org/2.0/repositories/#{BB_WORKSPACE}/#{repo}/pipelines/"
  found = []
  url = base
  params = { pagelen: 100, sort: '-created_on' }
  12.times do
    pg = http_get(url, params, true) or break
    vals = pg['values'] || []
    vals.each do |p|
      d = (Date.parse(p['created_on'].to_s) rescue nil) or next
      found << p if d >= start_date && d <= end_date && p.dig('state', 'result', 'name') == 'SUCCESSFUL'
    end
    oldest = (Date.parse(vals.last['created_on'].to_s) rescue nil) if vals.any?
    nxt = pg['next'].to_s
    break if nxt.empty? || vals.empty? || (oldest && oldest < start_date)
    url = nxt
    params = nil
  end
  found.sort_by { |p| p['created_on'] }.reverse
end

results = repos.map do |repo|
  progress "ci_coverage: #{repo} #{start_date}..#{end_date}"
  res = { repo: repo }
  cands = pipelines_in(repo, start_date, end_date)
  if cands.empty?
    next res.merge(status: 'skipped', reason: 'no successful pipeline in the period')
  end
  hit = nil
  checked = 0
  cands.first(max_try).each do |p|
    checked += 1
    steps = http_get(enc("https://api.bitbucket.org/2.0/repositories/#{BB_WORKSPACE}/#{repo}/pipelines/#{p['uuid']}/steps/"), nil, true)
    st = ((steps && steps['values']) || []).find { |s| s['name'].to_s =~ step_re && s.dig('state', 'result', 'name') == 'SUCCESSFUL' }
    next unless st
    cf = cache_dir.empty? ? nil : File.join(cache_dir, "cicov-#{p['uuid'].gsub(/[^0-9a-f]/i, '')}-#{st['uuid'].gsub(/[^0-9a-f]/i, '')}.json")
    parsed = (cf && File.exist?(cf)) ? JSON.parse(File.read(cf), symbolize_names: true) : nil
    unless parsed
      u = URI(enc("https://api.bitbucket.org/2.0/repositories/#{BB_WORKSPACE}/#{repo}/pipelines/#{p['uuid']}/steps/#{st['uuid']}/log"))
      begin
        r = net_fetch(u, token_for(u), '*/*')
        parsed = r.code == 200 ? (parse_summary(r.body.to_s) || {}) : {}
      rescue StandardError
        parsed = {}
      end
      File.write(cf, JSON.generate(parsed)) if cf && File.directory?(cache_dir)
    end
    next if parsed.empty?
    hit = parsed.merge(build_number: p['build_number'], date: p['created_on'].to_s[0, 10], ref: p.dig('target', 'ref_name'),
                       url: "https://bitbucket.org/#{BB_WORKSPACE}/#{repo}/pipelines/results/#{p['build_number']}")
    break
  end
  if hit
    res.merge(status: 'ok', **hit)
  else
    res.merge(status: 'skipped', reason: "no successful coverage step with a readable summary in the #{checked} newest successful pipeline(s)")
  end
end

ok = results.select { |r| r[:status] == 'ok' }
mean = ok.empty? ? nil : (ok.sum { |r| r[:stmts] } / ok.size).round(1)

if flag?(ARGV, 'json')
  puts JSON.pretty_generate(period: [start_date.to_s, end_date.to_s], repos_requested: repos.size,
                            repos_measured: ok.size, mean_stmts: mean, results: results)
  exit
end
puts "## CI code coverage #{start_date}..#{end_date} - #{ok.size}/#{repos.size} repos, mean statements #{mean || 'n/a'}%"
results.each do |r|
  puts r[:status] == 'ok' ? "- #{r[:repo]}: #{r[:stmts]}% stmts (pipeline ##{r[:build_number]}, #{r[:date]}) #{r[:url]}" : "- #{r[:repo]}: #{r[:status]} - #{r[:reason]}"
end
