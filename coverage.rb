#!/usr/bin/env ruby
# INTERNAL — runs each repo's unit tests locally and reports statement coverage.
#
#   BE (Go):   `make test`                     -> `coverage: N% of statements` / `total: (statements) N%`
#   FE (pnpm): `pnpm test:unit --coverage`     -> vitest/jest `All files | N |` row
#
# Repos come from okr-config.yml `coverage.repos` (default: bitbucket.copilot_repos),
# resolved against `coverage.search_roots` in order (first existing dir wins), so a
# repo may live in ~/mekari or ~/go/src/bitbucket.org/<workspace>.
#
# Safety: runs IN PLACE but never switches branch, pulls, or stashes. A repo with
# uncommitted changes is SKIPPED (a run could mix your WIP into the number). `make
# test` includes `fmt`, so the tree is re-checked afterwards and any change is
# reported (never reverted). One repo at a time; per-repo timeout.
#
# Usage: ruby coverage.rb [--repos=a,b] [--json]
# Cache: OKR_COV_CACHE=<dir> reuses a repo's result within one okr_fill run.
require_relative 'common'
require 'json'
require 'open3'
require 'fileutils'

cfg = CONFIG['coverage'] || {}
roots = Array(cfg['search_roots'] || ['~/mekari', "~/go/src/bitbucket.org/#{BB_WORKSPACE}"]).map { |r| File.expand_path(r) }
default_repos = cfg['repos'] || CONFIG.dig('bitbucket', 'copilot_repos') || []
repos = flag_value(ARGV, 'repos')&.split(',') || default_repos
repos -= Array(cfg['exclude'])   # excluded repos are not measured, reported or counted
timeout_s = (cfg['timeout_secs'] || 900).to_i
overrides = cfg['commands'] || {}
skip = cfg['skip'] || {}
cache_dir = ENV['OKR_COV_CACHE'].to_s

def sh(dir, cmd, timeout_s)
  out = +''
  status = nil
  Open3.popen2e(cmd, chdir: dir, pgroup: true) do |_i, oe, th|
    reader = Thread.new { out << oe.read.to_s }
    if th.join(timeout_s).nil?
      (Process.kill('TERM', -th.pid) rescue nil)
      reader.join(5)
      return [out, :timeout]
    end
    reader.join
    status = th.value.exitstatus
  end
  [out, status]
end

# .nvmrc may say "20.19.0", "v20", "lts/*"... Use that exact version if installed,
# else the newest installed one with the same major (never installs anything).
def resolve_node(wanted)
  root = File.join(File.expand_path(ENV['NVM_DIR'] || '~/.nvm'), 'versions', 'node')
  have = Dir.glob(File.join(root, 'v*')).map { |d| File.basename(d).sub('v', '') }
  return nil if have.empty?
  w = wanted.sub(/\Av/, '')
  return w if have.include?(w)
  major = w[/\A(\d+)/, 1]
  return nil unless major
  have.select { |v| v.start_with?("#{major}.") }.max_by { |v| v.split('.').map(&:to_i) }
end

def detect_command(dir, install_deps = false)
  mk = File.join(dir, 'Makefile')
  return ['make test', :be] if File.exist?(mk) && File.read(mk) =~ /^test\s*:/
  pj = File.join(dir, 'package.json')
  return [nil, nil] unless File.exist?(pj)
  scripts = (JSON.parse(File.read(pj))['scripts'] || {} rescue {})
  pm = if File.exist?(File.join(dir, 'pnpm-lock.yaml')) then 'pnpm'
       elsif File.exist?(File.join(dir, 'yarn.lock')) then 'yarn'
       else 'npm run'
       end
  cmd = if scripts.key?('test:coverage') then "#{pm} test:coverage"
        elsif scripts.key?('test:unit') then "#{pm} test:unit --run --coverage"
        elsif scripts.key?('test') then "#{pm} test --coverage"
        end
  return [nil, nil] unless cmd
  unless Dir.exist?(File.join(dir, 'node_modules'))
    return [nil, :no_deps, pm] unless install_deps
    cmd = "#{pm.split.first} install --frozen-lockfile && #{cmd}"
  end
  # Each FE repo pins its Node in .nvmrc; the non-interactive shell's default
  # Node is often too old for pnpm. CI=true keeps vitest/jest out of watch mode.
  if File.exist?(File.join(dir, '.nvmrc'))
    node = resolve_node(File.read(File.join(dir, '.nvmrc')).strip)
    return [nil, :no_node, File.read(File.join(dir, '.nvmrc')).strip] unless node
    cmd = %(bash -c 'export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"; . "$NVM_DIR/nvm.sh" && nvm use #{node} >/dev/null && CI=true #{cmd}')
  else
    cmd = "CI=true #{cmd}"
  end
  [cmd, :fe]
end

def parse_coverage(out)
  txt = out.gsub(/\e\[[\d;]*m/, '')
  if (m = txt.scan(/total:\s+\(statements\)\s+([\d.]+)%/).last)
    return [m[0].to_f, 'go total']
  end
  per_pkg = txt.scan(/coverage:\s+([\d.]+)% of statements/).flatten.map(&:to_f)
  return [(per_pkg.sum / per_pkg.size).round(1), "mean of #{per_pkg.size} package(s)"] unless per_pkg.empty?
  if (m = txt.match(/All files\s*\|\s*([\d.]+)/))
    return [m[1].to_f, 'All files (statements)']
  end
  [nil, nil]
end

def git(dir, args)
  o, _e, _s = Open3.capture3('git', '-C', dir, *args)
  o.strip
end

results = repos.map do |name|
  lock = nil
  if !cache_dir.empty?
    FileUtils.mkdir_p(cache_dir)
    lock = File.open(File.join(cache_dir, "cov-#{name}.lock"), File::CREAT | File::RDWR)
    lock.flock(File::LOCK_EX)   # a second agent waits, then reads the first one's result
  end
  cache_file = cache_dir.empty? ? nil : File.join(cache_dir, "cov-#{name}.json")
  if cache_file && File.exist?(cache_file)
    cached = JSON.parse(File.read(cache_file), symbolize_names: true)
    lock&.flock(File::LOCK_UN)
    lock&.close
    next cached
  end
  if skip.key?(name)
    res = { repo: name, status: 'skipped', reason: skip[name] }
    File.write(cache_file, JSON.generate(res)) if cache_file && File.directory?(cache_dir)
    lock&.flock(File::LOCK_UN)
    lock&.close
    next res
  end
  dir = roots.map { |r| File.join(r, name) }.find { |d| File.directory?(File.join(d, '.git')) }
  res = { repo: name }
  if dir.nil?
    res.merge!(status: 'skipped', reason: "no local checkout in #{roots.join(' | ')}")
  else
    cmd, kind, extra = overrides[name] ? [overrides[name], :custom] : detect_command(dir, cfg['install_deps'] == true)
    res[:path] = dir
    res[:ref] = "#{git(dir, %w[rev-parse --abbrev-ref HEAD])}@#{git(dir, %w[rev-parse --short HEAD])}"
    if kind == :no_deps
      res.merge!(status: 'error', reason: "node_modules missing - run `#{extra.split.first} install` in #{dir}, or set coverage.install_deps: true")
    elsif kind == :no_node
      res.merge!(status: 'error', reason: "Node #{extra} (from .nvmrc) is not installed - run: nvm install #{extra}")
    elsif cmd.nil?
      res.merge!(status: 'skipped', reason: 'no known test command (set coverage.commands.<repo>)')
    elsif !git(dir, %w[status --porcelain --untracked-files=no]).empty?
      res.merge!(status: 'skipped', reason: 'uncommitted changes to tracked files in the checkout (not touching it)')
    else
      progress "coverage: #{name} → #{cmd} (#{res[:ref]})"
      started = Time.now
      out, code = sh(dir, cmd, timeout_s)
      res[:command] = cmd
      res[:seconds] = (Time.now - started).round
      pct, how = parse_coverage(out)
      res[:tree_changed] = !git(dir, %w[status --porcelain --untracked-files=no]).empty?
      if code == :timeout
        res.merge!(status: 'error', reason: "timed out after #{timeout_s}s")
      elsif code != 0 && pct
        res.merge!(status: 'partial', coverage: pct, basis: how,
                   reason: "#{cmd} exited #{code} (coverage taken from the packages that ran): " \
                           "#{out.lines.map(&:strip).reject(&:empty?).last.to_s[0, 160]}")
      elsif code != 0
        res.merge!(status: 'error', reason: "#{cmd} exited #{code}: #{out.lines.last(3).join(' ').strip[0, 200]}")
      elsif pct.nil?
        res.merge!(status: 'error', reason: 'tests passed but no coverage figure found in the output')
      else
        res.merge!(status: 'ok', coverage: pct, basis: how)
      end
    end
  end
  FileUtils.mkdir_p(cache_dir) && File.write(cache_file, JSON.generate(res)) if cache_file
  lock&.flock(File::LOCK_UN)
  lock&.close
  res
end

ok = results.select { |r| %w[ok partial].include?(r[:status]) }
mean = ok.empty? ? nil : (ok.sum { |r| r[:coverage] } / ok.size).round(1)

if flag?(ARGV, 'json')
  puts JSON.pretty_generate(repos_requested: repos.size, repos_measured: ok.size, mean_coverage: mean,
                            repos_at_target: nil, results: results)
  exit
end
puts "## Code coverage (local `make test` / pnpm) — #{ok.size}/#{repos.size} repos measured, mean #{mean || 'n/a'}%"
puts
results.each do |r|
  line = r[:coverage] ? "#{r[:coverage]}% (#{r[:basis]}; #{r[:ref]}; #{r[:seconds]}s)#{r[:status] == 'partial' ? " PARTIAL: #{r[:reason]}" : ''}" : "#{r[:status]}: #{r[:reason]}"
  puts "- #{r[:repo]} — #{line}#{r[:tree_changed] ? ' ⚠️ test run modified files in the checkout' : ''}"
end
