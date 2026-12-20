require 'fileutils'
require 'json'
require 'open3'
require 'timeout'

root = File.expand_path(File.dirname(__FILE__))
abort 'Use only the owned Codex migration proof share' unless File.file?(File.join(root, 'agentvm-codex-proof'))
phase = ARGV.fetch(0)
home = File.join(Dir.home, '.codex')
codex = File.join(Dir.home, '.local', 'bin', 'codex')
project = File.join(root, 'Project')
active = '019b5d64-e8a0-7000-8000-000000000001'
archived = '019b5d64-e8a0-7000-8000-000000000002'
stamp = '2026-01-03T12:00:00.000Z'
result = File.join(root, phase + '-result.json')
boot = IO.popen(['/usr/sbin/sysctl', '-n', 'kern.bootsessionuuid'], &:read).strip
ENV.replace('HOME' => Dir.home, 'PATH' => '/usr/bin:/bin:/usr/sbin:/sbin', 'CODEX_HOME' => home)
Dir.chdir(project)

def assert(condition, message)
  raise message unless condition
end

def with_client(codex)
  Open3.popen3(codex, 'app-server', '--listen', 'stdio://') do |input, output, stderr, waiter|
    drain = Thread.new { stderr.read }
    sequence = 0
    call = lambda do |method, params|
      sequence += 1
      input.puts(JSON.generate(id: sequence, method: method, params: params))
      input.flush
      Timeout.timeout(12) do
        loop do
          line = output.gets
          raise "App Server closed during #{method}" unless line
          message = JSON.parse(line)
          if message['method'] && message['id']
            input.puts(JSON.generate(id: message['id'], error: { code: -32601, message: 'Proof reads history only' }))
            input.flush
          elsif message['id'] == sequence
            raise "#{method}: #{message['error']['message']}" if message['error']
            break message.fetch('result')
          end
        end
      end
    end
    begin
      call.call('initialize', clientInfo: { name: 'agentvm_migration_proof', version: '1' },
                capabilities: { experimentalApi: true })
      input.puts(JSON.generate(method: 'initialized'))
      input.flush
      yield call
    ensure
      input.close
      Process.kill('TERM', waiter.pid) unless waiter.join(3)
      drain.join(3)
    end
  end
end

def assert_resume(call, thread, project, content)
  found = call.call('thread/resume', threadId: thread, cwd: project).fetch('thread')
  assert(found['id'] == thread && found['cwd'] == project, 'Resume used an unexpected thread or project')
  turns = call.call('thread/turns/list', threadId: thread, limit: 10).fetch('data')
  assert(turns.length == 1, 'Expected one historical turn')
  items = call.call('thread/items/list', threadId: thread, turnId: turns.first.fetch('id'), limit: 10)
  assert(JSON.generate(items).include?(content), 'Resumed history did not contain its fixture message')
end

begin
  assert(%w[seed before-reboot after-reboot original].include?(phase), 'Unknown proof phase')
  assert(File.executable?(codex), 'The saved demo needs the offline Codex CLI installation')
  if phase == 'seed'
    assert(!File.exist?(result), 'Fixture already ran')
    %w[sessions archived_sessions].each do |folder|
      assert(Dir.glob(File.join(home, folder, '**', 'rollout-*')).empty?, 'Guest already has conversations')
    end
    assert(!File.exist?(File.join(home, 'config.toml')), 'Guest already has a Codex configuration')
    File.write(File.join(home, 'config.toml'), "model_reasoning_effort = \"high\"\n")
    [active, archived].each do |id|
      folder = id == archived ? 'archived_sessions' : 'sessions/2026/01/03'
      directory = File.join(home, folder)
      FileUtils.mkdir_p(directory)
      text = id == archived ? 'AgentVM archived proof message' : 'AgentVM active proof message'
      entries = [
        ['session_meta', { id: id, timestamp: stamp, cwd: project, originator: 'codex_cli_rs',
                           cli_version: '0.179.0', source: 'cli', model_provider: 'openai', history_mode: 'legacy' }],
        ['event_msg', { type: 'turn_started', turn_id: id, started_at: 1767441600 }],
        ['response_item', { type: 'message', role: 'user', content: [{ type: 'input_text', text: text }] }],
        ['event_msg', { type: 'user_message', message: text, kind: 'plain' }],
        ['event_msg', { type: 'turn_complete', turn_id: id, completed_at: 1767441601 }]
      ]
      lines = entries.map { |kind, payload| JSON.generate(type: kind, timestamp: stamp, payload: payload) }
      File.write(File.join(directory, "rollout-2026-01-03T12-00-00-#{id}.jsonl"), lines.join("\n") + "\n")
    end
    output, status = Open3.capture2(codex, 'migrate-rollouts', '--apply', '--json')
    assert(status.success? && JSON.parse(output).fetch('outcomes').map { |row| row['status'] } == %w[migrated migrated],
           'Codex could not create the native paginated fixture')
  end
  assert(File.read(File.join(home, 'config.toml')).include?('model_reasoning_effort = "high"'), 'Preference missing')
  with_client(codex) do |call|
    assert_resume(call, active, project, 'AgentVM active proof message') unless phase == 'before-reboot'
    listing = call.call('thread/list', archived: true, currentAccountOnly: false, modelProviders: [], limit: 20)
    assert(listing.fetch('data').any? { |thread| thread['id'] == archived }, 'Archived conversation missing')
    if phase == 'after-reboot'
      call.call('thread/unarchive', threadId: archived)
      assert_resume(call, archived, project, 'AgentVM archived proof message')
      call.call('thread/archive', threadId: archived)
    end
  end
  File.write(result, JSON.generate(phase: phase, boot: boot, ok: true))
rescue StandardError => error
  File.write(result, JSON.generate(phase: phase, boot: boot, ok: false, error: error.message))
  warn error.message
  exit 1
end
