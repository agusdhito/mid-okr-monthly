#!/usr/bin/env ruby
require 'yaml'
# INTERNAL — builds a cell-update plan for every OKR sheet of a folder.
#
# The skill (Claude) dumps each sheet's values with the Google Sheets connector
# into --sheets-dir as <file_id>.json: {"id","title","sheet","values":[[...]]}.
# This script reads B2 (person) and the [L#] tag in the title, runs the
# collectors for that person, maps KR rows by the TEXT of column C (never by
# row number: rows differ per level) and writes a plan the skill then applies.
#
# Usage: ruby okr_fill.rb <YYYY-MM|Qn-YYYY> --sheets-dir=DIR [--out=plan.json]
#          [--only=<file_id>] [--keep-existing] [--allow-floor] [--only-finished]
# Never writes to Google itself. Names stay out of stdout (file id + level only).
require 'json'
require 'tmpdir'
require 'fileutils'
require 'open3'
require 'date'

HERE = __dir__
args = ARGV.reject { |a| a.start_with?('--') }
label = args[0].to_s
unless label =~ /\A(\d{4}-\d{2}|Q[1-4]-\d{4})\z/i
  abort "Usage: ruby okr_fill.rb <YYYY-MM | Qn-YYYY> --sheets-dir=DIR [--out=FILE]\n" \
        "  Q3-2026 => Month-1 = 2026-07, Month-2 = 2026-08, Month-3 = 2026-09 (calendar quarters)\n" \
        "  2026-11 => only that month, in its Month-N column"
end

def opt(name)
  ARGV.find { |a| a.start_with?("--#{name}=") }&.split('=', 2)&.last
end

dir = opt('sheets-dir') or abort '--sheets-dir is required'
user_context_file = opt('user-context')   # STEP 1 output (per engineer)
mltc_dump = opt('mltc-dump')              # STEP 2 output (per quarter, all authors)
run_dir = opt('run-dir')                  # shared cache dir for parallel engineer agents
USER_CONTEXT_FILE = user_context_file
MLTC_DUMP = mltc_dump
# Engineering-initiative registry: a team Google Sheet the skill reads in STEP 0 with the Sheets
# connector and saves as {"values": [[...], ...]}; the path may contain {team}. Used for the
# tech-debt row of teams that set `techdebt_registry` in okr-config.yml.
TD_REGISTRY = opt('techdebt-registry')
SKIP = (opt('skip') || '').split(',').map { |k| k.strip.to_sym }  # e.g. --skip=mltc: collector not run, its cells left untouched
VERBOSE = ARGV.include?('--verbose')
LOG_FILE = opt('log')
LOG_TAG = [opt('only').to_s[0, 8]].reject(&:empty?).join
LOCK = Mutex.new

# Verbose log: every step prints a timestamped line to stderr (and to --log=FILE),
# prefixed with the engineer's file id, so a long run is never silent.
def vlog(msg)
  return unless VERBOSE
  line = "[#{Time.now.strftime('%H:%M:%S')}]#{LOG_TAG.empty? ? '' : "[#{LOG_TAG}]"} #{msg}"
  LOCK.synchronize do
    warn line
    File.open(LOG_FILE, 'a') { |f| f.puts line } if LOG_FILE
  end
end
out_file = opt('out') || File.join(dir, 'plan.json')
only = opt('only')
overwrite = !ARGV.include?('--keep-existing')   # default: the sheet is updated every run; a different old value is replaced
allow_floor = ARGV.include?('--allow-floor')

include_partial = ARGV.include?('--include-partial') || (label =~ /\AQ/i && !ARGV.include?('--only-finished'))
# ASSUMPTION: calendar quarters (Q1 = Jan-Mar ... Q4 = Oct-Dec).
all_months = if label =~ /\AQ([1-4])-(\d{4})\z/i
               q = Regexp.last_match(1).to_i
               yr = Regexp.last_match(2).to_i
               (0..2).map { |k| Date.new(yr, (q - 1) * 3 + 1 + k, 1) }
             else
               [Date.parse("#{label}-01")]
             end
months = []
not_finished = []
all_months.each do |first|
  last = Date.new(first.year, first.month, -1)
  idx = ((first.month - 1) % 3) + 1
  partial = last >= Date.today
  # a month still in progress is measured only up to today and flagged PARTIAL everywhere
  per = [first.to_s, (partial ? Date.today : last).to_s]
  entry = [first.strftime('%Y-%m'), idx, per, partial]
  if partial && !include_partial
    not_finished << entry[0]
  else
    months << entry
  end
end
abort "No finished month in #{label} (use --include-partial for a month still in progress)." if months.empty?
# Coverage is measured on the CURRENT checkout, so it can only describe "now":
# it is filled for the latest month of the run, never retroactively.
coverage_month = months.last[0]

KR_RULES = [
  [:copilot,    /copilot/i],
  [:review,     /time to review/i],
  [:efficiency, /efficiency score/i],
  [:mltc,       /lead time for change/i],
  [:pic,        /deliver end-to-end/i],
  [:techdebt,   /register x tech debt/i],
  [:prodbugs,   /bug and ft on production/i],
  [:coverage,   /\Acode coverage/i],
  [:docs,       /technical documentation/i],
  [:stagingbugs, /leak to staging/i],
  [:ai_sdlc,    /ai-assisted reviews across the sdlc/i],
  [:ai_rca,     /ai-assisted reviews for rca/i]
].freeze

KR_LABELS = { copilot: 'Copilot PR % (full+partial)', review: 'PR review time (mean days)',
              efficiency: 'Efficiency score per week', mltc: 'MLTC median lead time (days)',
              pic: 'PIC initiatives (Epics done)', techdebt: 'Tech debt items',
              prodbugs: 'Production bugs (TBB)', coverage: 'Code coverage',
              docs: 'Technical documentation coverage', stagingbugs: 'Bugs leaked to staging (Y P0/P1, Z P2-P4)',
              ai_sdlc: 'AI-assisted reviews across SDLC (PRs only)', ai_rca: 'AI-assisted RCA' }.freeze

# Returns [parsed_json_or_nil, exit_status, stderr]. The collector's own progress
# lines are streamed to the verbose log as they happen (prefixed with its name).
def run_json(script, person, cache, *argv)
  res = run_json_once(script, person, cache, *argv)
  if res[0].nil? && ![3, 4].include?(res[1])
    vlog "RETRY #{script} once after a failure (exit #{res[1]})"
    sleep 8
    res = run_json_once(script, person, cache, *argv)
  end
  res
end

def run_json_once(script, person, cache, *argv)
  env = { 'OKR_PERSON' => person, 'OKR_HTTP_CACHE' => cache }
  env['OKR_USER_CONTEXT'] = USER_CONTEXT_FILE if USER_CONTEXT_FILE
  env['OKR_TEAM'] = $sheet_team if $sheet_team   # per-sheet team (title tag or --team)
  vlog "start #{script} #{argv.reject { |x| x.start_with?('--level') }.first(2).join(' ')}"
  out = +''
  err = +''
  status = nil
  Open3.popen3(env, 'ruby', File.join(HERE, script), *argv, '--json') do |i, o, e, th|
    i.close
    t_out = Thread.new { out << o.read.to_s }
    t_err = Thread.new do
      e.each_line { |l| err << l; vlog("  #{script}: #{l.strip.sub(/\A\[\d\d:\d\d:\d\d\]\s*/, '')}") unless l.strip.empty? }
    end
    t_out.join
    t_err.join
    status = th.value
  end
  vlog "done  #{script} (exit #{status.exitstatus})"
  return [nil, status.exitstatus, err] unless status.success?
  [JSON.parse(out), 0, err]
rescue JSON::ParserError
  [nil, 1, 'collector did not return JSON']
end

def collect(person, level, period, cache, with_coverage)
  jobs = {
    copilot: ['copilot.rb', *period],
    review: ['review_time.rb', *period, "--level=#{level}", '--include-unrequested'],
    efficiency: ['efficiency.rb', *period, "--level=#{level}"],
    mltc: ['okr_mltc.rb', *period] + (MLTC_DUMP ? ["--from=#{MLTC_DUMP.gsub('{team}', $sheet_team.to_s)}"] : []),
    evidence: ['evidence.rb', *period],
    extra: ['jira_extra.rb', *period],
    ai: ['ai_usage.rb', *period]
  }.reject { |k, _| SKIP.include?(k) }
  res = {}
  threads = jobs.map { |k, a| Thread.new { res[k] = run_json(a[0], person, cache, *a[1..]) } }
  # Coverage is a TEAM table: every service of the sheet's team (coverage.repos, else
  # bitbucket.copilot_repos, minus coverage.exclude), read from CI logs so any month works.
  # Same for every engineer of the team; the shared cache makes repeat sheets cheap.
  unless SKIP.include?(:coverage)
    threads << Thread.new { res[:coverage] = run_json('ci_coverage.rb', person, cache, *period) }
  end
  threads.each(&:join)
  res
end

# "0.00" and "0", "5.00" and "5", "100.00%" and "100%" are the same number: only a
# different NUMBER is a real conflict (the sheet shows whatever format the cell has).
def same_value?(a, b)
  return true if a == b
  na = a.to_s.strip.delete('%')
  nb = b.to_s.strip.delete('%')
  return false unless na =~ /\A-?\d+(\.\d+)?\z/ && nb =~ /\A-?\d+(\.\d+)?\z/
  (na.to_f - nb.to_f).abs < 0.005
end

# ---- write ledger: never change what a person edited ----
# ~/.okr-monthly/ledger/<file_id>.json = { "ALL!H10" => "<value the script last wrote>" }, filled by
# `ruby ledger.rb commit <plan.json>` after STEP 4 writes and reads back. A cell may be changed only
# when it still holds the script's own last write, or is empty and was never written by the script.
# A value a person typed, changed or cleared is never touched (status 'kept'); there is no override flag.
LEDGER_DIR = File.expand_path(ARGV.find { |a| a.start_with?('--ledger-dir=') }&.split('=', 2)&.last ||
                              ENV['OKR_LEDGER_DIR'] || '~/.okr-monthly/ledger')
# Template placeholder text in the Hyperlink column that the script may append under (not a person's edit).
TEMPLATE_LINK_DEFAULTS = (((YAML.load_file(File.join(__dir__, 'okr-config.yml'))['template_link_defaults'] rescue nil) || []) +
                          ['idp.mekari.io', 'Postman documenter updated', 'NEW - DORA Metric Talenta Integration',
                           'Integration & Officeless OKR 25Q3',
                           'https://mekari.pagerduty.com/analytics/overview-dashboard/BK7tz9BNtXBwD_l_knviSw',
                           "https://jurnal.atlassian.net/jira/dashboards/11440?maximized=44037 - Can\u2019t find link"]).uniq
KEPT_NOTE = "edited by a person (differs from the script's last write, or never written by the script) - not changed"

def norm_txt(s)
  s.to_s.delete("\r").lines.map(&:rstrip).join("\n").strip
end

def load_ledger(file_id)
  p = File.join(LEDGER_DIR, "#{file_id}.json")
  File.exist?(p) ? (JSON.parse(File.read(p)) rescue {}) : {}
end

def script_owned?(ledger, cell, existing)
  prev = ledger[cell]
  !prev.nil? && (same_value?(existing, prev) || norm_txt(existing) == norm_txt(prev))
end

# Status for a value / % Achievement cell.
def cell_status(ledger, cell, existing, new_v, overwrite)
  if existing.to_s.strip.empty?
    ledger.key?(cell) ? 'kept' : 'new'            # a person cleared what the script wrote -> keep it empty
  elsif same_value?(existing, new_v) || norm_txt(existing) == norm_txt(new_v) then 'same'
  elsif !script_owned?(ledger, cell, existing) then 'kept'
  elsif overwrite then 'overwrite'
  else 'conflict'
  end
end

# May the script write the Hyperlink cell at all? (empty, its own last write, or only template text)
def link_writable?(ledger, cell, orig)
  o = norm_txt(orig)
  return !ledger.key?(cell) if o.empty?
  script_owned?(ledger, cell, orig) || TEMPLATE_LINK_DEFAULTS.any? { |t| norm_txt(t) == o }
end

def fmt(num)
  (num.to_f % 1).zero? ? num.to_i.to_s : num.to_s
end

def links(items, cap = nil)
  items = items.compact.uniq
  return items unless cap
  items.first(cap) + (items.size > cap ? ["(+#{items.size - cap} more)"] : [])
end

def col_letter(i)
  i < 26 ? ('A'.ord + i).chr : 'A' + ('A'.ord + i - 26).chr
end

# ---- tech-debt registry (team Google Sheet) ----
# Rows whose Target Quarter is the run quarter and whose PIC cell names this engineer. PIC cells hold
# short names ("Jelly", "Jelly, Yadagiri"); a PIC token matches when all its words are words of the
# engineer's B2 name or Jira display name. WON'T FIX items are not counted.
def registry_rows(team)
  return nil unless TD_REGISTRY
  path = TD_REGISTRY.gsub('{team}', team.to_s)
  return nil unless File.exist?(path)
  vals = JSON.parse(File.read(path))['values'] || []
  # Header row = the first row with a Title column and a PIC column. Two layouts are supported:
  # a "Target Quarter" column (one tab for all quarters, e.g. Flex), or no quarter column (one tab
  # per quarter, e.g. Integration "26Q4 Engineering Initiatives": every row belongs to that quarter).
  norm = ->(c) { c.to_s.split("\n").first.to_s.strip.downcase }
  hi = vals.index { |r| r.any? { |c| norm.(c).start_with?('title') } && r.any? { |c| norm.(c).start_with?('pic') } } or return nil
  hdr = vals[hi].map { |c| norm.(c) }
  col = ->(*names) { hdr.index { |h| names.any? { |n| h.start_with?(n) } } }
  c = { title: col.('title'), type: col.('type'), pic: col.('pic'), quarter: col.('target quarter', 'estimation pick up'),
        status: col.('status'), notes: col.('notes'), link: col.('jira link') }
  return nil if c.values_at(:title, :pic).any?(&:nil?)
  vals[(hi + 1)..].map { |r| c.transform_values { |i| i ? r[i].to_s.strip : nil } }
                  .reject { |r| r[:title].to_s.empty? }
                  .map { |r| r.merge(urls: "#{r[:link]} #{r[:notes]}".scan(%r{https?://\S+})) }
end

def registry_items(rows, quarter, names)
  words = names.compact.map { |n| n.downcase.scan(/[a-z]+/) }.reject(&:empty?)
  rows.select do |r|
    next false if r[:quarter] && !r[:quarter].delete(' ').casecmp?(quarter)   # nil = per-quarter tab
    next false if r[:status].to_s =~ /won.?t fix/i
    r[:pic].to_s.split(%r{,|&|\band\b|\n|/}i).map { |t| t.downcase.scan(/[a-z]+/) }.reject(&:empty?)
           .any? { |tok| words.any? { |w| (tok - w).empty? } }
  end
end

# ---- % Achievement (column K): per-month score 0..1 vs the target, averaged over Month-1..3 ----
# Thresholds come from the Initiatives text of the standard template; override under `scoring:` in okr-config.yml.
SCORING = {
  'copilot_pct' => 50.0, 'review_days' => 2.0, 'efficiency_week' => 2.25, 'coverage_pct' => 90.0,
  'mltc_days' => 5.0, 'staging_z_max' => 4, 'prodbugs_max' => 4, 'techdebt_min' => 2, 'ai_sdlc_pct' => 70.0
}.merge((YAML.load_file(File.join(__dir__, 'okr-config.yml'))['scoring'] rescue nil) || {}).freeze

def num(v)
  v.to_s[/-?\d+(\.\d+)?/]&.to_f
end

def cap1(x)
  [[x, 0.0].max, 1.0].min
end

# Returns 0..1, or nil when the KR has no numeric target (left blank).
def month_score(kind, v, s = SCORING)
  v = v.to_s
  case kind
  when :copilot    then (n = num(v)) && cap1(n / s['copilot_pct'])
  when :review     then (n = num(v)) && (n <= s['review_days'] ? 1.0 : cap1(s['review_days'] / n))
  when :efficiency then (n = num(v)) && cap1(n / s['efficiency_week'])
  when :coverage   then (n = num(v)) && cap1(n / s['coverage_pct'])
  when :mltc       then (n = num(v)) && (n <= s['mltc_days'] ? 1.0 : cap1(s['mltc_days'] / n))
  when :docs       then v =~ /not documented/i ? 0.0 : ((n = num(v)) && cap1(n / 100.0))
  when :stagingbugs
    y, z = v.scan(/\d+/).map(&:to_i)
    y && z ? ((y.zero? && z <= s['staging_z_max']) ? 1.0 : 0.0) : nil
  when :prodbugs   then (n = num(v)) && (n <= s['prodbugs_max'] ? 1.0 : 0.0)
  when :techdebt   then (n = num(v)) && cap1(n / s['techdebt_min'])
  when :ai_sdlc    then (n = v[/\((\d+(\.\d+)?)%\)/, 1]&.to_f) && cap1(n / s['ai_sdlc_pct'])
  when :ai_rca     then v =~ /no rca/i ? 1.0 : ((m = v.match(%r{(\d+)/(\d+)})) && m[2].to_i.positive? ? cap1(m[1].to_f / m[2].to_i) : nil)
  end
end

# Targets differ per level (L1/L2/L3 templates), so read them from THIS sheet's KR text (col C) and
# Initiatives text (col E); fall back to the `scoring:` defaults when the text has no number.
def sheet_targets(kr_text, init_text)
  t = SCORING.dup
  both = "#{kr_text}\n#{init_text}"
  g = ->(re, txt = both) { txt[re, 1]&.to_f }
  { 'copilot_pct' => [/(\d+(?:\.\d+)?)\s*%/, init_text], 'review_days' => [/<=?\s*(\d+(?:\.\d+)?)\s*days/i, kr_text],
    'efficiency_week' => [/>=?\s*(\d+(?:\.\d+)?)/, kr_text], 'coverage_pct' => [/(\d+(?:\.\d+)?)\s*%/, init_text],
    'mltc_days' => [/<=?\s*(\d+(?:\.\d+)?)\s*days/i, init_text], 'staging_z_max' => [/Z:\s*\d+\s*-\s*(\d+)/, init_text],
    'prodbugs_max' => [/(\d+)\s*bugs/i, init_text], 'techdebt_min' => [/Register\s+(\d+)/i, init_text],
    'ai_sdlc_pct' => [/(?:≥|>=)\s*(\d+(?:\.\d+)?)\s*%/, init_text] }.each do |key, (re, txt)|
    v = g.(re, txt)
    t[key] = v if v && v.positive?
  end
  t
end

# Team per sheet: --team=X wins; else the first team whose `title_tags` appears in the file
# title (e.g. "[Talenta Integration]"); else `default_team`. Collectors get it as OKR_TEAM,
# and --mltc-dump may contain {team} so each team reads its own dump.
TEAMS_CFG = (YAML.load_file(File.join(__dir__, 'okr-config.yml')) rescue {}) || {}
def team_for_title(title)
  forced = opt('team')
  return forced if forced && !forced.empty?
  teams = TEAMS_CFG['teams'].is_a?(Hash) ? TEAMS_CFG['teams'] : {}
  hit = teams.find { |_, t| Array((t || {})['title_tags']).any? { |tag| title.to_s.downcase.include?(tag.to_s.downcase) } }
  (hit && hit[0]) || TEAMS_CFG['default_team']
end

LINK_NOTE = 'evidence links appended'
cache = run_dir ? File.join(File.expand_path(run_dir), 'cache') : Dir.mktmpdir('okr-cache-')
FileUtils.mkdir_p(cache)
evidence_rows = []
vlog "run start: #{label}, months=#{months.map(&:first).join(',')}, cache=#{run_dir ? 'shared run-dir' : 'private'}"
plan = []
skipped = []
begin
  Dir.glob(File.join(dir, '*.json')).sort.each do |f|
    next if File.expand_path(f) == File.expand_path(out_file)
    sh = JSON.parse(File.read(f))
    id = sh['id'] || File.basename(f, '.json')
    next if only && id != only
    level = sh['title'].to_s[/\[(L\d)\]/, 1]
    $sheet_team = team_for_title(sh['title'])
    vlog "team #{$sheet_team || '(none)'}"
    rows = sh['values'] || []
    person = rows.dig(1, 1).to_s.strip
    unless rows.dig(0, 1).to_s =~ /\Ayour name\z/i
      skipped << { file_id: id, reason: "B1 is not the 'Your Name' header (layout changed) - B2 not trusted" }
      next
    end
    if person.empty? || person =~ /<YOUR_NAME>/i
      skipped << { file_id: id, reason: 'B2 empty or still a template placeholder' }
      next
    end
    if USER_CONTEXT_FILE
      ctx = (JSON.parse(File.read(USER_CONTEXT_FILE)) rescue nil)
      unless ctx && ctx['name'].to_s.casecmp?(person)
        skipped << { file_id: id, reason: 'user_context.json missing or not for the name in B2 (run STEP 1 for this sheet first)' }
        vlog 'SKIP: user_context does not match B2'
        next
      end
      vlog 'user_context loaded for the B2 name (account id resolved in step 1)'
    end
    unless level
      skipped << { file_id: id, reason: 'no [L#] tag in the file title' }
      next
    end
    hdr_i = rows.index { |r| r.any? { |c| c.to_s =~ /\AMonth-1 Value/i } }
    unless hdr_i
      skipped << { file_id: id, reason: 'header row with "Month-1 Value" not found' }
      next
    end
    ledger = load_ledger(id)
    # All months of the quarter are collected in parallel; the shared cache dedupes overlapping calls.
    futures = {}
    months.each { |m, _i, per, _p| futures[m] = Thread.new { collect(person, level, per, cache, m == coverage_month) } }
    link_text = {}
    raw = Hash.new { |h, k| h[k] = {} }   # kind => { month => value } for the achievement column
    kr_row = {}
    months.each do |month, month_idx, period, partial|
      hdr = rows[hdr_i]
      val_col = hdr.index { |c| c.to_s =~ /\AMonth-#{month_idx} Value/i }
      kr_col = hdr.index { |c| c.to_s =~ /\AKey Results/i } || 2
      link_col = hdr.index { |c| c.to_s =~ /\AHyperlink/i }
      tab = sh['sheet'] || 'ALL'

      wanted = {}
      rows.each_with_index do |r, i|
        next if i <= hdr_i
        text = r[kr_col].to_s
        next if text.empty? || text =~ /\AExample/i
        kind = KR_RULES.find { |_, re| text =~ re }&.first
        wanted[kind] = i if kind && !wanted.key?(kind)
      end

      vlog "month #{month} (Month-#{month_idx}): collecting #{period[0]}..#{period[1]}"
      data = futures[month].value
      vlog "month #{month}: collectors finished, mapping #{wanted.size} KR row(s)"
      codes = data.values.map { |(_, c, _)| c }
      if codes.include?(3) || codes.include?(4)
        why = if codes.include?(3)
                'B2 name has no single exact active Jira match'
              else
                data.values.map { |(_, _, e)| e.to_s.lines.map(&:strip).find { |l| l.start_with?('person lookup failed') } }.compact.first ||
                  'Jira person lookup failed'
              end
        skipped << { file_id: id, month: month, level: level, reason: why }
        next
      end
      get = ->(k) { data[k] && data[k][0] }
      values = {}
      ev = {}
      cell_ev = {}   # shorter version for the cell when it differs from the full evidence
      if (j = get.(:copilot)) && j['pct']
        values[:copilot] = "#{fmt(j['pct'])}%"
        ev[:copilot] = links(j['prs'].map { |p| p['url'] })
      end
      if (j = get.(:review)) && j['summary']
        values[:review] = fmt(j['summary']['mean'])
        ev[:review] = links(j['reviews'].map { |r| r['url'] })
      end
      eff_floor = false
      if (j = get.(:efficiency))
        avg = j['average_score'].values.first
        values[:efficiency] = fmt(avg) if avg
        eff_floor = j['streams_failed'].values.any?
        ev[:efficiency] = links(j['evidence'].values.flatten.map { |e| e['url'] })
      end
      if (j = get.(:mltc)) && j['median_days']
        values[:mltc] = fmt(j['median_days'])
        ev[:mltc] = links(j['prs'].map { |p| p['url'] })
      end
      if (j = get.(:evidence))
        { pic: 'PIC initiatives (Epics done)', techdebt: 'Tech debt items',
          prodbugs: 'Production bugs (TBB)' }.each do |k, title|
          list = j.dig('jira', title)
          next if list.nil?
          values[k] = list.size.to_s
          ev[k] = links(list.map { |i| i['url'] })
        end
      end

      hold = {}
      soft = {}   # notes that are shown but do NOT block the write
      if (reg = registry_rows($sheet_team))
        q = "#{month[0, 4]}Q#{(month[5, 2].to_i - 1) / 3 + 1}"
        ctx_name = USER_CONTEXT_FILE && (JSON.parse(File.read(USER_CONTEXT_FILE))['jira_display_name'] rescue nil)
        items = registry_items(reg, q, [person, ctx_name])
        done = items.count { |r| r[:status].to_s =~ /\Adone/i }
        values[:techdebt] = "#{items.size} registered (#{done} done) in #{q} registry"
        ev[:techdebt] = items.map { |r| "#{r[:title].lines.first.to_s.strip} [#{r[:type]}, #{r[:status]}] #{r[:urls].last}".strip }
        cell_ev[:techdebt] = items.map { |r| r[:urls].last || r[:title].lines.first.to_s.strip }
        soft[:techdebt] = "from the team engineering-initiative registry (Target Quarter #{q}, PIC = this engineer; WON'T FIX excluded)"
      end
      hold[:efficiency] = 'FLOOR: a stream (docs/oncall) could not be read' if eff_floor

      if (j = get.(:extra))
        d = j['docs']
        if d['tickets'].to_i.positive?
          docd = d['rows'].select { |r| r['documented'] }
          undoc = d['rows'].reject { |r| r['documented'] }.map { |r| r['key'] }
          values[:docs] = d['documented'].zero? ? 'Not documented' : "#{fmt(d['pct'])}% (#{d['documented']}/#{d['tickets']} documented)"
          ev[:docs] = links(docd.map { |r| r['url'] }) +
                      d['rows'].reject { |r| r['documented'] }.map { |r| "NOT DOCUMENTED: #{r['key']} #{r['url']}" }
          cell_ev[:docs] = links(docd.map { |r| r['url'] }, 6) +
                           (undoc.empty? ? [] : ["NOT-DOCUMENTED: #{undoc.first(10).join(' ')}#{undoc.size > 10 ? " (+#{undoc.size - 10} more)" : ''}"])
        end
        sb = j['staging_bugs']
        values[:stagingbugs] = "Y: #{sb['y_major']} / Z: #{sb['z_minor']}"
        ev[:stagingbugs] = sb['bugs'].map { |b| "#{b['key']} #{b['priority']} #{b['labels'].inspect} #{b['url']}" }
        cell_ev[:stagingbugs] = links(sb['bugs'].map { |b| b['url'] }, 8)
        soft[:stagingbugs] = 'ASSUMPTION: a Bug assigned to the engineer with a QA-found label (from_tc / from_automation / ' \
                             "automation-found / from_exploratory) counts as leaked; #{sb['assigned_bugs_total']} bug(s) assigned in the period, production (TBB) excluded"
      end

      if (j = get.(:coverage)) && j['repos_requested'].to_i.positive?
        measured = j['results'].select { |r| r['stmts'] }
        unless measured.empty?
          # Only services whose CI prints coverage count; services without CI coverage are
          # excluded (named in the note), never held and never scored as 0.
          mean = (measured.sum { |r| r['stmts'] } / measured.size).round(1)
          values[:coverage] = "Mean #{mean}% (#{measured.size} services with CI coverage)\n" +
                              measured.map { |r| "| #{r['repo']} | #{r['stmts']}% |" }.join("\n")
          ev[:coverage] = measured.map { |r| "#{r['repo']}: #{r['stmts']}% statements / #{r['branch']}% branches (CI pipeline ##{r['build_number']}, #{r['date']}) #{r['url']}" }
          cell_ev[:coverage] = measured.map { |r| r['url'] }
          bad = j['results'].reject { |r| r['status'] == 'ok' }
          soft[:coverage] = "excluded (no CI coverage this month): #{bad.map { |r| r['repo'] }.join(', ')}" unless bad.empty?
        end
      end

      if (j = get.(:ai))
        sd = j['ai_sdlc']
        if sd['pr_total'].to_i.positive?
          values[:ai_sdlc] = "PRs only: #{sd['pr_with_ai_review']}/#{sd['pr_total']} PRs with AI review (#{fmt(sd['pct'])}%)"
          ev[:ai_sdlc] = sd['prs'].map { |p| "#{p['ai_review'] ? 'AI-REVIEWED' : 'no AI review'}: #{p['url']}" }
          cell_ev[:ai_sdlc] = links(sd['prs'].select { |p| p['ai_review'] }.map { |p| p['url'] }, 8)
          soft[:ai_sdlc] = 'PRD / RFC / estimation / test-design reviews are not recorded in Jira, Confluence or Bitbucket, so only PRs are counted'
        end
        rc = j['ai_rca']
        if rc['checked']['confluence'] && rc['checked']['jira']
          values[:ai_rca] = rc['count'].zero? ? 'No RCA in period' : "#{rc['ai_assisted']}/#{rc['count']} RCA with AI-assisted analysis"
          ev[:ai_rca] = rc['items'].map { |r| "#{r['source']}#{r['ai'] ? ' AI-ASSISTED' : ''}: #{r['title']} #{r['url']}" }
          soft[:ai_rca] = 'covers RCA pages the engineer authored/edited and Jira issues linked Post-Incident Reviews or labelled rca'
        else
          hold[:ai_rca] = "UNVERIFIED: RCA check incomplete (confluence #{rc['checked']['confluence'] ? 'ok' : 'FAILED'}, jira #{rc['checked']['jira'] ? 'ok' : 'FAILED'})"
        end
      end

      wanted.each do |kind, i|
        row = rows[i]
        unless values.key?(kind)
          src = { pic: :evidence, techdebt: :evidence, prodbugs: :evidence, docs: :extra,
                  stagingbugs: :extra, ai_sdlc: :ai, ai_rca: :ai }.fetch(kind, kind)
          reason = if data[src].nil?
                     'no data collected for this KR'
                   elsif data[src][0].nil?
                     err = data[src][2].to_s.lines.map(&:strip).reject { |l| l.empty? || l.start_with?('[') }.last(2).join(' | ')
                     "collector failed (exit #{data[src][1]}): #{err[0, 200]}"
                   elsif kind == :coverage && data[:coverage][0] && data[:coverage][0]['results'].to_a.any?
                     'coverage not measured: ' + data[:coverage][0]['results'].map { |r| "#{r['repo']} #{r['status']} (#{r['reason'].to_s[0, 120]})" }.join('; ')
                   else
                     'no data in period'
                   end
          skipped << { file_id: id, month: month, level: level, kr: kind, row: i + 1, reason: reason }
          next
        end
        existing = row[val_col].to_s.strip
        new_v = values[kind]
        vcell = "#{tab}!#{col_letter(val_col)}#{i + 1}"
        status = cell_status(ledger, vcell, existing, new_v, overwrite)
        raw[kind][month] = new_v unless hold[kind] && !allow_floor
        kr_row[kind] = i
        note = nil
        if hold[kind]
          note = hold[kind]
          status = 'held' unless allow_floor || status == 'same'
        end
        note = KEPT_NOTE if status == 'kept'
        note = [note, soft[kind], ("PARTIAL MONTH: data through #{Date.today}" if partial)].compact.join(' | ')
        note = nil if note.empty?
        plan << { file_id: id, month: month, level: level, kr: kind, cell: vcell,
                  value: new_v, existing: existing, status: status, note: note }
        items = ev[kind] && !ev[kind].empty? ? ev[kind] : ['(no item)']
        shown = status == 'held' ? 'held (not written)' : (%w[conflict kept].include?(status) ? 'kept existing' : 'filled')
          items.each { |it| evidence_rows << [month, KR_LABELS[kind], new_v, shown, note.to_s, it] }
        vlog "  #{kind} -> #{col_letter(val_col)}#{i + 1} = #{new_v.to_s[0, 40]} [#{status}]"
        next unless link_col && ev[kind] && !ev[kind].empty?
        orig = row[link_col].to_s
        lcell = "#{tab}!#{col_letter(link_col)}#{i + 1}"
        unless link_writable?(ledger, lcell, orig)
          unless plan.any? { |pp| pp[:file_id] == id && pp[:cell] == lcell }
            plan << { file_id: id, month: month, level: level, kr: kind, cell: lcell, value: orig, existing: orig,
                      status: 'kept', note: KEPT_NOTE }
          end
          next
        end
        cur = link_text[i] || orig
        base = cur.sub(/\n?\[#{month}[^\]]*\][^\n]*/, '')   # drop only THIS month's earlier line
        mark = partial ? "[#{month} partial->#{Date.today}]" : "[#{month}]"
        nl = "#{base}\n#{mark} #{(cell_ev[kind] || links(ev[kind], 8)).join(' ')}".lstrip
        link_text[i] = nl      # next month builds on this text, so no month overwrites another
        plan.reject! { |pp| pp[:file_id] == id && pp[:cell] == lcell }   # keep only the final text per cell
        plan << { file_id: id, month: month, level: level, kr: kind, cell: lcell,
                  value: nl, existing: orig, status: nl == orig ? 'same' : 'new', note: LINK_NOTE }
      end
    end
    # ---- column K: average of the monthly scores (only when the run covers Month-1..3) ----
    hdr = rows[hdr_i]
    ach_col = hdr.index { |c| c.to_s =~ /\A% Achievement/i }
    kr_col_k = hdr.index { |c| c.to_s =~ /\AKey Results/i } || 2
    if ach_col && months.map { |m| m[1] }.sort == [1, 2, 3]
      tab = sh['sheet'] || 'ALL'
      raw.each do |kind, per_month|
        r0 = kr_row[kind]
        tg = sheet_targets(rows[r0][kr_col_k].to_s, rows[r0][4].to_s)
        scores = per_month.values.map { |v| month_score(kind, v, tg) }.compact
        next if scores.empty?
        avg = (scores.sum / scores.size * 100).round(1)
        r = kr_row[kind]
        existing = rows[r][ach_col].to_s.strip
        val = "#{fmt(avg)}%"
        kcell = "#{tab}!#{col_letter(ach_col)}#{r + 1}"
        status = cell_status(ledger, kcell, existing, val, overwrite)
        note = status == 'kept' ? KEPT_NOTE : "average of #{scores.size}/3 monthly scores vs target (see scoring in okr-config.yml)"
        plan << { file_id: id, month: label, level: level, kr: :"#{kind}_achievement", cell: "#{tab}!#{col_letter(ach_col)}#{r + 1}",
                  value: val, existing: existing, status: status, note: note }
        vlog "  #{kind} achievement -> #{col_letter(ach_col)}#{r + 1} = #{val} [#{status}]"
      end
    elsif ach_col
      vlog 'achievement column skipped: run does not cover Month-1..3'
    end
  end
ensure
  FileUtils.rm_rf(cache) unless run_dir   # a shared run-dir is cleaned by the orchestrator
end

evidence_tab = { title: "OKR Evidence #{label}",
                 header: ['Month', 'Key Result', 'Value', 'Status', 'Note', 'Evidence (link / item)'],
                 rows: evidence_rows }
vlog "plan done: #{plan.size} cell write(s), #{skipped.size} skipped, #{evidence_rows.size} evidence row(s)"
File.write(out_file, JSON.pretty_generate(label: label, evidence_tab: evidence_tab, months: months.map { |m, i, per| { month: m, column: "Month-#{i}", period: per } },
                                          not_finished: not_finished, writes: plan, skipped: skipped))
puts "INTERNAL — okr_fill plan for #{label}: " + months.map { |m, i, _| "#{m} -> Month-#{i}" }.join(", ") + " -> #{out_file}"
puts "Not finished, skipped: #{not_finished.join(", ")} (use --include-partial)" unless not_finished.empty?
puts
puts '| file | month | KR | cell | value | status |'
puts '|---|---|---|---|---|---|'
plan.reject { |p| p[:note] == LINK_NOTE }.each do |p|
  puts "| #{p[:file_id][0, 8]}… | #{p[:month]} | #{p[:kr]} | #{p[:cell]} | #{p[:value]} | " \
       "#{p[:status]}#{p[:note] ? " (#{p[:note]})" : ''} |"
end
puts
skipped.each { |s| puts "- skipped #{s[:file_id][0, 8]}… #{s[:month]} #{s[:kr]} — #{s[:reason]}" }
puts "\nWrites apply only to status new/overwrite. kept = edited by a person, never written; conflict/held need your explicit OK."
