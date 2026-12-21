# Shared helpers for okr-monthly collectors.
# Auth comes from ATLASSIAN_EMAIL / ATLASSIAN_API_TOKEN env vars — never hardcode tokens.
require 'net/http'
require 'socket'
require 'openssl'
require 'json'
require 'uri'
require 'date'
require 'time'
require 'yaml'

# Config lives next to the scripts (~/scripts/okr-config.yml). The skill dir is
# kept as a fallback so an older layout still resolves; override with OKR_CONFIG.
CONFIG_CANDIDATES = [
  ENV['OKR_CONFIG'],
  File.join(__dir__, 'okr-config.yml'),
  File.join(__dir__, 'config.yml'),
  File.expand_path('../config.yml', __dir__),
  File.expand_path('~/.claude/skills/okr-monthly/config.yml')
].compact.freeze
CONFIG_PATH = CONFIG_CANDIDATES.find { |c| File.exist?(c) }
unless CONFIG_PATH
  abort "Cannot find okr-config.yml. Looked in:\n  #{CONFIG_CANDIDATES.join("\n  ")}\n" \
        'Set OKR_CONFIG=/path/to/okr-config.yml to point at it explicitly.'
end
CONFIG = YAML.load_file(CONFIG_PATH)

# Teams: `teams:` in okr-config.yml holds per-team overrides (oncall board, repo lists, MLTC
# pipeline patterns, JQL) deep-merged over the shared config: hashes merge, anything else
# (arrays, strings) replaces. Team = --team=X, else OKR_TEAM, else `default_team`.
# A team name not in `teams:` aborts rather than silently using another team's repos.
def deep_merge_cfg(base, over)
  return over unless base.is_a?(Hash) && over.is_a?(Hash)
  base.merge(over) { |_, a, b| deep_merge_cfg(a, b) }
end
TEAM = (ARGV.find { |a| a.start_with?('--team=') }&.split('=', 2)&.last || ENV['OKR_TEAM'] ||
        CONFIG['default_team']).to_s.strip
unless TEAM.empty? || !CONFIG['teams'].is_a?(Hash)
  team_key = CONFIG['teams'].keys.find { |k| k.to_s.casecmp?(TEAM) }
  abort "Unknown team #{TEAM.inspect}; okr-config.yml teams: #{CONFIG['teams'].keys.join(', ')}" unless team_key
  CONFIG.replace(deep_merge_cfg(CONFIG, (CONFIG['teams'][team_key] || {}).reject { |k, _| k == 'title_tags' }))
end

# scope_repos: when non-empty, EVERY repo list (copilot, review/efficiency, MLTC, coverage)
# is limited to these repos. Add more repos here later; remove the key for the full list.
# An explicit --repos=a,b on a script still wins.
SCOPE_REPOS = Array(CONFIG['scope_repos']).map(&:to_s)
unless SCOPE_REPOS.empty?
  bb_cfg = (CONFIG['bitbucket'] ||= {})
  bb_cfg['copilot_repos'] = SCOPE_REPOS
  if (m = bb_cfg['mltc'])
    m['service_repos'] = Array(m['service_repos']) & SCOPE_REPOS
    m['monolith_repos'] = Array(m['monolith_repos']) & SCOPE_REPOS
  end
  (CONFIG['coverage'] ||= {})['repos'] = SCOPE_REPOS
end

EMAIL = ENV['ATLASSIAN_EMAIL'].to_s
if EMAIL.empty?
  abort "Missing ATLASSIAN_EMAIL.\n  export ATLASSIAN_EMAIL=\"you@mekari.com\""
end

# Tokens are per-service: Atlassian issues Jira, Confluence and Bitbucket tokens
# separately now, so a single unscoped token is no longer the norm. Each service
# falls back to ATLASSIAN_API_TOKEN when a dedicated one isn't set.
FALLBACK_TOKEN = ENV['ATLASSIAN_API_TOKEN'].to_s
SERVICE_TOKENS = {
  jira: ['ATLASSIAN_JIRA_TOKEN', ENV['ATLASSIAN_JIRA_TOKEN'].to_s],
  confluence: ['ATLASSIAN_CONFLUENCE_TOKEN', ENV['ATLASSIAN_CONFLUENCE_TOKEN'].to_s],
  bitbucket: ['BITBUCKET_API_TOKEN', ENV['BITBUCKET_API_TOKEN'].to_s]
}.freeze

# Jira and Confluence share the same host, so the /wiki path prefix is what
# separates them.
def service_for(uri)
  return :bitbucket if uri.host.to_s.include?('bitbucket.org')
  path = uri.path.to_s
  return :confluence if path.start_with?('/wiki') || path.start_with?("/ex/confluence")
  :jira
end

def token_for(uri)
  svc = service_for(uri)
  var, token = SERVICE_TOKENS[svc]
  token = FALLBACK_TOKEN if token.empty?
  if token.empty?
    abort "Missing #{svc} credentials for #{uri.host}.\n" \
          "Create a token at https://id.atlassian.com/manage-profile/security/api-tokens then:\n" \
          "  export #{var}=\"...\"   (or export ATLASSIAN_API_TOKEN for all three)"
  end
  token
end

JIRA_SITE = CONFIG.dig('jira', 'site').to_s.chomp('/')
CLOUD_ID = CONFIG.dig('jira', 'cloud_id').to_s
# API bases: the gateway when a cloud id is configured (required for scoped
# tokens), the site otherwise. *_SITE constants stay for building links people click.
JIRA_BASE = CLOUD_ID.empty? ? JIRA_SITE : "https://api.atlassian.com/ex/jira/#{CLOUD_ID}"
CONFLUENCE_SITE = "#{JIRA_SITE}/wiki"
CONFLUENCE_BASE = CLOUD_ID.empty? ? CONFLUENCE_SITE : "https://api.atlassian.com/ex/confluence/#{CLOUD_ID}"
BB_WORKSPACE = CONFIG.dig('bitbucket', 'workspace')

# --- Per-person mode ----------------------------------------------------------
# OKR_PERSON="Display Name" (or --as="Display Name") makes every collector act
# for that person instead of the token owner: `currentUser()` in JQL/CQL is
# replaced by their accountId and my_display_name returns their display name.
# Resolution needs the Jira user-search scope. Not found / ambiguous exits 3 so
# okr_fill.rb can skip that sheet instead of guessing.
PERSON_ARG = (ARGV.find { |a| a.start_with?('--as=') }&.split('=', 2)&.last || ENV['OKR_PERSON']).to_s.strip

def person_profile
  return nil if PERSON_ARG.empty?
  # STEP 1 output: user_context.rb resolved this person already - reuse it.
  ctx_file = ENV['OKR_USER_CONTEXT'].to_s
  if !ctx_file.empty? && File.exist?(ctx_file)
    ctx = JSON.parse(File.read(ctx_file))
    if ctx['name'].to_s.casecmp?(PERSON_ARG)
      # name = Atlassian (Jira/Confluence) display name; bb_name = name Bitbucket shows on PRs.
      # Older context files have neither key: both fall back to the B2 name (previous behaviour).
      return (@person_profile ||= { id: ctx['jira_account_id'],
                                    name: (ctx['jira_display_name'] || ctx['name']).to_s,
                                    bb_name: (ctx['bitbucket_display_name'] || ctx['jira_display_name'] || ctx['name']).to_s })
    end
  end
  @person_profile ||= begin
    res = http_get("#{JIRA_BASE}/rest/api/3/user/search", { query: PERSON_ARG, maxResults: 50 }, true)
    if res.nil?
      if http_get("#{JIRA_BASE}/rest/api/3/myself", nil, true).nil?
        warn 'person lookup failed: Jira token REJECTED (expired/revoked) - create a new one at ' \
             'https://id.atlassian.com/manage-profile/security/api-tokens and re-export ATLASSIAN_JIRA_TOKEN'
      else
        warn 'person lookup failed: Jira token works but lacks user-search / read:jira-user scope'
      end
      exit 4
    end
    active = res.select { |u| u['active'] != false && u['accountType'].to_s != 'app' }
    exact = active.select { |u| u['displayName'].to_s.strip.casecmp?(PERSON_ARG) }
    # Fallback: same letters ignoring case/spaces/punctuation ("first.last" == "First Last"). Still needs exactly 1.
    if exact.empty?
      exact = active.select { |u| name_key(u['displayName']) == name_key(PERSON_ARG) }
      warn 'person lookup: no exact match; matched the B2 name ignoring case/punctuation' if exact.size == 1
    end
    if exact.size != 1
      warn "person lookup: #{exact.size} exact active match(es) for the B2 name (need exactly 1)"
      exit 3
    end
    { id: exact.first['accountId'], name: exact.first['displayName'] }   # Bitbucket shares the Atlassian profile name
  end
end

# Replaces currentUser() with the target person's accountId (no-op without a person).
def subst_me(query)
  prof = person_profile
  prof ? query.to_s.gsub('currentUser()', %("#{prof[:id]}")) : query.to_s
end

# Optional on-disk cache for GETs (Bitbucket, Jira, Confluence) (OKR_HTTP_CACHE=<dir>). okr_fill.rb
# points every collector run at one per-run dir so a team-wide PR scan is paid
# once, not once per person. The dir holds internal PR data: it is deleted at
# the end of the run.
def http_cache_path(uri)
  dir = ENV['OKR_HTTP_CACHE'].to_s
  return nil if dir.empty?
  require 'digest'
  File.join(dir, Digest::SHA1.hexdigest(uri.to_s) + '.json')
end

IPV4_CACHE = {}
IPV4_LOCK = Mutex.new
def ipv4_for(host)
  IPV4_LOCK.synchronize do
    return IPV4_CACHE[host] if IPV4_CACHE.key?(host)
    IPV4_CACHE[host] = begin
      Addrinfo.getaddrinfo(host, nil, Socket::AF_INET, :STREAM).first&.ip_address
    rescue StandardError
      nil
    end
  end
end

# --- Transport ----------------------------------------------------------------
# curl is the primary transport: Ruby 2.6's Net::HTTP hangs on connect in this
# environment (IPv6-first, no fallback; verified 2026-12-10 - raw TCP/TLS fine, Net::HTTP
# times out, curl answers in <1s). Credentials go to curl on STDIN (-K -), never on the
# command line, so they do not show in `ps`. Net::HTTP stays as the fallback.
require 'open3'
NetResp = Struct.new(:code, :body)
class NetFail < StandardError; end
CURL_BIN = ['/usr/bin/curl', '/opt/homebrew/bin/curl', '/usr/local/bin/curl'].find { |c| File.executable?(c) }

def curl_quote(str)
  %("#{str.to_s.gsub('\\', '\\\\\\').gsub('"', '\\"')}")
end

def net_fetch(uri, token, accept = 'application/json')
  if CURL_BIN && ENV['OKR_TRANSPORT'] != 'ruby'
    cfg = "user = #{curl_quote("#{EMAIL}:#{token}")}\nheader = \"Accept: #{accept}\"\nurl = #{curl_quote(uri.to_s)}\n"
    # Non-JSON fetches (pipeline step logs) answer with a 307 to a signed download URL: follow it.
    # curl does not forward the credentials to a different host (no --location-trusted).
    follow = accept == 'application/json' ? [] : ['-L']
    out, err, st = Open3.capture3(CURL_BIN, '-sS', *follow, '--connect-timeout', '20', '--max-time', '90',
                                  '-K', '-', '-w', "\n%{http_code}", stdin_data: cfg)
    raise NetFail, "curl exit #{st.exitstatus}: #{err.to_s.lines.first.to_s.strip[0, 80]}" unless st.success?
    body, _, code = out.rpartition("\n")
    raise NetFail, 'curl returned no HTTP status' if code.to_i.zero?
    return NetResp.new(code.to_i, body)
  end
  req = Net::HTTP::Get.new(uri)
  req.basic_auth(EMAIL, token)
  req['Accept'] = accept
  http = Net::HTTP.new(uri.hostname, uri.port)
  http.use_ssl = true
  http.read_timeout = 60
  http.open_timeout = 20
  r = http.start { |h| h.request(req) }
  NetResp.new(r.code.to_i, r.body)
end

# soft = true returns nil on a 4xx instead of aborting (for optional queries like
# configurable JQL that may not match the Jira instance). `soft` is positional on
# purpose — a keyword arg would swallow trailing params hashes in Ruby 3.
def http_get(url, params = nil, soft = false)
  uri = URI(url)
  uri.query = URI.encode_www_form(params) if params && !params.empty?
  cache_file = http_cache_path(uri)
  return JSON.parse(File.read(cache_file)) if cache_file && File.exist?(cache_file)
  attempts = 0
  loop do
    attempts += 1
    begin
      res = net_fetch(uri, token_for(uri))
    rescue NetFail, Errno::ECONNRESET, Errno::ETIMEDOUT, Errno::EPIPE, Errno::ECONNREFUSED, SocketError,
           Net::OpenTimeout, Net::ReadTimeout, OpenSSL::SSL::SSLError, EOFError => e
      # A transient network error must not kill a multi-minute run: back off and retry.
      warn "[net] #{e.class} on #{uri.host}#{uri.path[0, 60]} - retry #{attempts}/6" if ENV['OKR_NET_LOG'] != '0'
      if attempts >= 6
        return nil if soft
        abort "Network error (#{e.class}) kept failing for #{uri}"
      end
      sleep(5 * attempts)   # 5,10,15,20,25s: rides out a short stall
      next
    end
    code = res.code.to_i
    if code == 429 || code >= 500
      if attempts >= 4
        return nil if soft
        abort "Request kept failing (HTTP #{code}) for #{uri}"
      end
      sleep(2 * attempts)
      next
    end
    unless (200..299).cover?(code)
      return nil if soft
      hint = if [401, 403].include?(code)
               var = SERVICE_TOKENS[service_for(uri)][0]
               "\nYour #{var} can't access #{uri.host} — create a fresh token at " \
               'https://id.atlassian.com/manage-profile/security/api-tokens and re-export it.'
             else
               ''
             end
      abort "HTTP #{code} for #{uri}\n#{res.body.to_s[0, 300]}#{hint}"
    end
    if cache_file && File.directory?(File.dirname(cache_file))
      tmp = "#{cache_file}.#{Process.pid}.#{Thread.current.object_id}.tmp"   # atomic: parallel agents share this dir
      File.write(tmp, res.body)
      File.rename(tmp, cache_file)
    end
    return JSON.parse(res.body)
  end
end

# Follows Bitbucket cursor pagination, yielding each item in `values`.
def bitbucket_each(url, params = nil)
  loop do
    page = http_get(url, params)
    (page['values'] || []).each { |v| yield v }
    nxt = page['next']
    break if nxt.nil? || nxt.to_s.empty?
    url = nxt
    params = nil
  end
end

# Paginated Jira search (new /search/jql endpoint). Returns array of issues.
def jira_search(jql, fields, soft = false)
  issues = []
  token = nil
  loop do
    params = { jql: subst_me(jql), fields: fields.join(','), maxResults: 100 }
    params[:nextPageToken] = token if token
    page = http_get("#{JIRA_BASE}/rest/api/3/search/jql", params, soft)
    return nil if page.nil?
    issues.concat(page['issues'] || [])
    token = page['nextPageToken']
    break if token.nil? || token.to_s.empty?
  end
  issues
end

def jira_myself
  @jira_myself ||= http_get("#{JIRA_BASE}/rest/api/3/myself")
end

# Jira and Bitbucket display names are the same Atlassian account; prefer Jira
# (it's what issue assignees are matched against) and fall back to Bitbucket
# when the token is Bitbucket-scoped.
# Letters only, lower-case: the key two spellings of one person's name share.
def name_key(s)
  s.to_s.downcase.gsub(/[^[:alpha:]]/, '')
end

# Name as Bitbucket shows it (PR author / reviewer matching).
def my_display_name
  return (person_profile[:bb_name] || person_profile[:name]) if person_profile
  @display_name ||= begin
    jira = http_get("#{JIRA_BASE}/rest/api/3/myself", nil, true)
    jira ? jira['displayName'] : http_get('https://api.bitbucket.org/2.0/user')['display_name']
  end
end

# Name as Jira / Confluence show it (Confluence version authors).
def my_atlassian_name
  return person_profile[:name] if person_profile
  my_display_name
end

# Args: "YYYY-MM" | "YYYY-MM-DD YYYY-MM-DD" | none (previous calendar month).
# Flags (--foo / --foo=bar) are ignored here; read them from ARGV yourself.
def parse_range(argv)
  dates = argv.reject { |a| a.start_with?('--') }
  if dates[0] =~ /\A\d{4}-\d{2}\z/
    first = Date.parse("#{dates[0]}-01")
    [first, Date.new(first.year, first.month, -1)]
  elsif dates[0] && dates[1]
    [Date.parse(dates[0]), Date.parse(dates[1])]
  else
    last_prev = Date.new(Date.today.year, Date.today.month, 1) - 1
    [Date.new(last_prev.year, last_prev.month, 1), last_prev]
  end
end

def flag_value(argv, name)
  arg = argv.find { |a| a.start_with?("--#{name}=") }
  arg && arg.split('=', 2)[1]
end

def flag?(argv, name)
  argv.include?("--#{name}")
end

# Business hours between two times: 24h/day, weekends excluded
# (same definition as the original MLTC scripts).
def business_hours(start_time, end_time)
  total = 0.0
  current = start_time
  while current < end_time
    unless current.saturday? || current.sunday?
      if current.to_date == end_time.to_date
        total += (end_time - current) / 3600.0
      else
        end_of_day = Time.new(current.year, current.month, current.day, 23, 59, 59, current.utc_offset)
        total += (end_of_day - current + 1) / 3600.0
      end
    end
    current = Time.new(current.year, current.month, current.day, 0, 0, 0, current.utc_offset) + 86_400
  end
  total.round(2)
end

def median(numbers)
  return nil if numbers.empty?
  sorted = numbers.sort
  mid = sorted.size / 2
  sorted.size.odd? ? sorted[mid] : ((sorted[mid - 1] + sorted[mid]) / 2.0).round(2)
end

def progress(msg)
  warn "[#{Time.now.strftime('%H:%M:%S')}] #{msg}"
end

# --- Additions for the OKR row 10/11/12 collectors ---------------------------

# Strict period parsing: these collectors bucket by week, so an explicit
# start_date AND end_date are required (no month shorthand, no defaulting).
def require_range(argv, script)
  dates = argv.reject { |a| a.start_with?('--') }
  unless dates.size == 2 && dates.all? { |d| d =~ /\A\d{4}-\d{2}-\d{2}\z/ }
    abort "Usage: ruby #{script} <start_date> <end_date> [flags]\n" \
          "  both dates required, format YYYY-MM-DD\n" \
          "  e.g. ruby #{script} 2026-07-01 2026-09-30"
  end
  start_date = Date.parse(dates[0])
  end_date = Date.parse(dates[1])
  abort "start_date #{start_date} is after end_date #{end_date}" if start_date > end_date
  [start_date, end_date]
end

# Level config (weights + targets differ per L1/L2/L3 in the OKR template).
def level_config(argv)
  level = (flag_value(argv, 'level') || CONFIG['default_level'] || 'L1').upcase
  cfg = CONFIG.dig('levels', level)
  unless cfg
    have = (CONFIG['levels'] || {}).keys.join(', ')
    abort "No targets for level #{level} in config.yml (have: #{have}).\n" \
          "Add a levels.#{level} block — do not reuse another level's numbers, the templates differ."
  end
  [level, cfg]
end

# ISO week key (Monday-start), e.g. "2026-W36". Used as the efficiency bucket.
def week_key(date)
  d = date.respond_to?(:to_date) ? date.to_date : date
  format('%d-W%02d', d.cwyear, d.cweek)
end

# Every ISO week touched by the period, in order.
def weeks_in(start_date, end_date)
  keys = []
  d = start_date
  while d <= end_date
    k = week_key(d)
    keys << k unless keys.include?(k)
    d += 1
  end
  keys
end

# Working days (Mon-Fri) of a given ISO week that fall inside the period —
# the efficiency divider is 5, but a partial first/last week would otherwise
# be scored against a full week.
def working_days_in_week(key, start_date, end_date)
  d = start_date
  count = 0
  while d <= end_date
    count += 1 if week_key(d) == key && !d.saturday? && !d.sunday?
    d += 1
  end
  count
end

# Paginated Confluence CQL search. Returns array of results (may be empty).
def confluence_search(cql, limit = 100)
  results = []
  start = 0
  loop do
    page = http_get("#{CONFLUENCE_BASE}/rest/api/search",
                    { cql: subst_me(cql), limit: limit, start: start }, true)
    # nil on the first page means the call failed (bad CQL or, more often, a
    # Confluence token without content/search scope) — that is NOT "no docs".
    return (results.empty? ? nil : results) if page.nil?
    batch = page['results'] || []
    results.concat(batch)
    break if batch.size < limit
    start += limit
  end
  results
end

# Fallback for tokens WITHOUT search:confluence: walks the v2 pages list
# (needs only read:page:confluence), newest-modified first, until a page's
# latest edit predates start_date. v2 has no "contributor" filter, so:
#   1. pages you created or last edited are taken directly;
#   2. candidate spaces = spaces of those pages + confluence.extra_spaces;
#   3. other people's pages in candidate spaces get a version-history lookup
#      (threaded) and are kept if YOU authored a version inside the window.
# Titles matching confluence.exclude_title_regex are dropped BEFORE step 3.
# Remaining gap: a page you edited, in a space where you never authored or
# last-edited anything and that is not in extra_spaces. Add such spaces to
# confluence.extra_spaces. Returns [{id:, title:, url:, last_modified:,
# my_id:, versions:}] (versions only when looked up), or nil if unreachable.
def confluence_pages_v2(start_date, end_date, max_pages: 200, deep: true)
  me = person_profile ? { 'accountId' => person_profile[:id] } : http_get("#{CONFLUENCE_BASE}/rest/api/user/current", nil, true)
  return nil if me.nil? || me['accountId'].to_s.empty?
  my_id = me['accountId']
  excl = CONFIG.dig('confluence', 'exclude_title_regex').to_s
  excl_re = excl.empty? ? nil : Regexp.new(excl)
  all = []
  cursor = nil
  max_pages.times do
    params = { limit: 250, sort: '-modified-date' }
    params[:cursor] = cursor if cursor
    page = http_get("#{CONFLUENCE_BASE}/api/v2/pages", params, true)
    return (all.empty? ? nil : finish_v2(all, my_id, start_date, end_date, deep)) if page.nil?
    batch = page['results'] || []
    done = false
    batch.each do |pg|
      v = pg['version'] || {}
      edited = conf_time(v['createdAt'])
      if edited && edited.to_date < start_date
        done = true
        next
      end
      next if excl_re && pg['title'].to_s =~ excl_re
      all << pg
    end
    cursor = page.dig('_links', 'next').to_s[/[?&]cursor=([^&]+)/, 1]
    break if done || batch.empty? || cursor.nil?
  end
  finish_v2(all, my_id, start_date, end_date, deep)
end

def finish_v2(all, my_id, start_date, end_date, deep)
  mine, others = all.partition { |pg| pg['authorId'] == my_id || pg.dig('version', 'authorId') == my_id }
  results = mine.map { |pg| v2_row(pg, my_id, nil) }
  if deep
    spaces = mine.map { |pg| pg['spaceId'].to_s }.reject(&:empty?).uniq
    extra = Array(CONFIG.dig('confluence', 'extra_spaces')).map(&:to_s)
    unless extra.empty?
      keys = http_get("#{CONFLUENCE_BASE}/api/v2/spaces", { keys: extra.join(','), limit: 250 }, true)
      spaces |= ((keys && keys['results']) || []).map { |sp| sp['id'].to_s }
      spaces |= extra.grep(/\A\d+\z/)
    end
    cand = others.select { |pg| spaces.include?(pg['spaceId'].to_s) }
    progress "  checking version history of #{cand.size} other-author page(s) in #{spaces.size} space(s)"
    queue = Queue.new
    cand.each { |pg| queue << pg }
    found = []
    lock = Mutex.new
    window = (start_date..end_date)
    workers = Array.new(8) do
      Thread.new do
        loop do
          pg = (queue.pop(true) rescue nil)
          break if pg.nil?
          vers = confluence_versions_v2(pg['id'])
          next unless vers.any? { |v| v[:author_id] == my_id && v[:at] && window.cover?(v[:at].to_date) }
          lock.synchronize { found << v2_row(pg, my_id, vers) }
        end
      end
    end
    workers.each(&:join)
    results.concat(found)
  end
  results
end

def v2_row(pg, my_id, versions)
  webui = pg.dig('_links', 'webui')
  { id: pg['id'], title: pg['title'], my_id: my_id, versions: versions,
    url: webui ? "#{CONFLUENCE_SITE}#{webui}" : nil,
    last_modified: pg.dig('version', 'createdAt') }
end

# Confluence ISO-8601 timestamp -> Time (nil if absent). Self-contained: parse_bb_time lives in
# bb_prs.rb, which not every collector loads (ai_usage.rb did not, so all its page dates were nil).
def conf_time(str)
  str.to_s.empty? ? nil : (Time.parse(str.to_s) rescue nil)
end

# Version history of one page via v2: [{author_id:, at: Time}]
def confluence_versions_v2(page_id)
  r = http_get("#{CONFLUENCE_BASE}/api/v2/pages/#{page_id}/versions", { limit: 250 }, true)
  ((r && r['results']) || []).map { |v| { author_id: v['authorId'], at: conf_time(v['createdAt']) } }
end

def render_template(template, vars)
  vars.reduce(template.to_s) { |acc, (k, v)| acc.gsub("{#{k}}", v.to_s) }
end
