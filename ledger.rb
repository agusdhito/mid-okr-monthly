#!/usr/bin/env ruby
# INTERNAL - the write ledger that stops okr_fill.rb from changing anything a person edited.
#
# ~/.okr-monthly/ledger/<file_id>.json maps each cell the script wrote to the value it wrote.
# okr_fill.rb changes a cell only when it is empty and was never written, or when it still holds
# that exact value; anything a person typed, changed or cleared is reported as `kept`.
#
#   ruby ledger.rb commit <plan.json>...      after STEP 4 wrote a plan AND the read-back matched:
#                                             records every new/overwrite cell as the script's value
#   ruby ledger.rb adopt <file_id> <cells.json>
#                                             mark cells the lead confirms as script data (e.g. after a
#                                             manual re-fill); cells.json = {"ALL!H15": "value", ...}
#   ruby ledger.rb forget <file_id> <cell>... the script gives up those cells (they become a person's)
#   ruby ledger.rb show <file_id>
# Override with OKR_LEDGER_DIR=<dir>.
require 'json'
require 'fileutils'

DIR = File.expand_path(ENV['OKR_LEDGER_DIR'] || '~/.okr-monthly/ledger')
FileUtils.mkdir_p(DIR)

def path(id)
  File.join(DIR, "#{id}.json")
end
def ledger_load(id)
  File.exist?(path(id)) ? JSON.parse(File.read(path(id))) : {}
end
def save(id, h)
  File.write(path(id), JSON.pretty_generate(h.sort.to_h))
end

cmd, *args = ARGV
case cmd
when 'commit'
  abort 'usage: ledger.rb commit <plan.json>...' if args.empty?
  args.each do |pf|
    plan = JSON.parse(File.read(pf))
    by_file = Hash.new { |h, k| h[k] = {} }
    plan['writes'].each do |w|
      next unless %w[new overwrite].include?(w['status'])
      next if w['value'].to_s.strip.empty?
      by_file[w['file_id']][w['cell']] = w['value'].to_s
    end
    by_file.each do |id, cells|
      h = ledger_load(id).merge(cells)
      save(id, h)
      puts "#{id[0, 8]}: #{cells.size} cell(s) recorded (#{h.size} in ledger)"
    end
  end
when 'adopt'
  id, file = args
  abort 'usage: ledger.rb adopt <file_id> <cells.json>' unless id && file
  cells = JSON.parse(File.read(file)).reject { |_, v| v.to_s.strip.empty? }
  save(id, ledger_load(id).merge(cells.transform_values(&:to_s)))
  puts "#{id[0, 8]}: adopted #{cells.size} cell(s)"
when 'forget'
  id, *cells = args
  abort 'usage: ledger.rb forget <file_id> <cell>...' if id.nil? || cells.empty?
  h = ledger_load(id)
  cells.each { |c| h.delete(c) }
  save(id, h)
  puts "#{id[0, 8]}: forgot #{cells.size} cell(s)"
when 'show'
  id = args.first or abort 'usage: ledger.rb show <file_id>'
  ledger_load(id).each { |c, v| puts "#{c}\t#{v.to_s.lines.first.to_s.strip[0, 80]}" }
else
  abort 'usage: ledger.rb commit|adopt|forget|show ...'
end
