require 'fileutils'
require 'json'
require 'open3'
require 'socket'
require 'timeout'

FIXTURE_KEY = 'not-a-real-key-agentvm-migration-proof'.freeze
FIXTURE_ANSWER = 'AgentVM authenticated loopback proof'.freeze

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

def authenticated_turn(codex)
  server = TCPServer.new('127.0.0.1', 0)
  port = server.addr[1]
  connected = false
  received = false
  handler = Thread.new do
    Thread.current.report_on_exception = false
    Timeout.timeout(50) do
      client = server.accept
      connected = true
      begin
        request = client.gets
        headers = {}
        while (line = client.gets) && line.strip != ''
          name, value = line.split(':', 2)
          headers[name.downcase] = value.strip if value
        end
        valid = request&.start_with?('POST /v1/responses ') && headers['authorization'] == "Bearer #{FIXTURE_KEY}"
        assert(valid, 'The local fixture did not receive the copied test sign-in')
        received = true
        length = Integer(headers.fetch('content-length'))
        assert(length.positive? && length < 1_048_576, 'Unexpected local fixture request size')
        client.read(length)
        message = { id: 'agentvm-message', type: 'message', role: 'assistant', status: 'completed',
                    content: [{ type: 'output_text', text: FIXTURE_ANSWER, annotations: [] }] }
        response = { id: 'agentvm-response', object: 'response', created_at: 0, status: 'completed',
                     model: 'gpt-5-mini', output: [message],
                     usage: { input_tokens: 1, output_tokens: 1, total_tokens: 2,
                              input_tokens_details: { cached_tokens: 0 },
                              output_tokens_details: { reasoning_tokens: 0 } } }
        events = [
          ['response.created', { response: response.merge(status: 'in_progress', output: []) }],
          ['response.output_item.added', { output_index: 0, item: message.merge(status: 'in_progress', content: []) }],
          ['response.output_text.delta', { output_index: 0, item_id: message[:id], content_index: 0, delta: FIXTURE_ANSWER }],
          ['response.output_item.done', { output_index: 0, item: message }],
          ['response.completed', { response: response }]
        ]
        body = events.map { |type, data| "event: #{type}\ndata: #{JSON.generate(data.merge(type: type))}\n\n" }.join
        client.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: #{body.bytesize}\r\n\r\n")
        client.write(body)
      ensure
        client.close
      end
    end
    true
  end
  settings = [
    'model_provider="agentvm_fixture"',
    'model_providers.agentvm_fixture.name="AgentVM loopback"',
    "model_providers.agentvm_fixture.base_url=\"http://127.0.0.1:#{port}/v1\"",
    'model_providers.agentvm_fixture.wire_api="responses"',
    'model_providers.agentvm_fixture.requires_openai_auth=true',
    'features.api_key_model_discovery=false',
    'analytics.enabled=false',
    'check_for_update_on_startup=false'
  ].flat_map { |setting| ['-c', setting] }
  input, output, stderr, waiter = Open3.popen3(
    codex, *settings, 'exec', '--skip-git-repo-check', '--ephemeral',
    '--model', 'gpt-5-mini', '--sandbox', 'read-only', 'Reply with the fixture text', pgroup: true
  )
  input.close
  reader = Thread.new do
    Thread.current.report_on_exception = false
    answered = false
    output.each_line { |line| answered = true if line.include?(FIXTURE_ANSWER) }
    answered
  end
  drain = Thread.new do
    Thread.current.report_on_exception = false
    IO.copy_stream(stderr, File::NULL)
  end
  unless waiter.join(55) && handler.join(1) && reader.join(2) && drain.join(2)
    state = if received
              'after authenticating'
            elsif connected
              'after reaching the local endpoint'
            else
              'before reaching the local endpoint'
            end
    raise "Codex did not finish its local turn #{state}"
  end
  assert(handler.value && waiter.value.success? && reader.value, 'The local authenticated turn failed')
rescue Timeout::Error
  raise 'Codex did not complete the local endpoint request'
ensure
  if waiter && [waiter, reader, drain].compact.any?(&:alive?)
    begin
      Process.kill('TERM', -waiter.pid)
      unless waiter.join(2) && reader&.join(1) && drain&.join(1)
        Process.kill('KILL', -waiter.pid)
      end
    rescue Errno::ESRCH
      # The process exited between the check and the signal.
    end
    waiter.join(2)
  end
  server&.close
  handler&.kill
  output&.close
  stderr&.close
  reader&.join(2)
  drain&.join(2)
end

begin
  assert(%w[seed before-reboot after-reboot original].include?(phase), 'Unknown proof phase')
  assert(File.executable?(codex), 'The saved demo needs the offline Codex CLI installation')
  if phase == 'seed' && File.exist?(result)
    previous = JSON.parse(File.read(result))
    assert(previous['phase'] == 'seed' && !previous['ok'], 'Fixture already passed')
  elsif phase == 'seed'
    %w[sessions archived_sessions].each do |folder|
      assert(Dir.glob(File.join(home, folder, '**', 'rollout-*')).empty?, 'Guest already has conversations')
    end
    assert(!File.exist?(File.join(home, 'config.toml')), 'Guest already has a Codex configuration')
    assert(!File.exist?(File.join(home, 'auth.json')), 'Proof source already has a file sign-in')
    File.write(File.join(home, 'config.toml'), "model_reasoning_effort = \"high\"\ncli_auth_credentials_store = \"file\"\n")
    _, _, login = Open3.capture3(codex, 'login', '--with-api-key', stdin_data: FIXTURE_KEY + "\n")
    assert(login.success? && File.file?(File.join(home, 'auth.json')), 'Could not seed the synthetic file sign-in')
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
  auth = File.join(home, 'auth.json')
  assert(File.file?(auth) && File.stat(auth).mode & 0o077 == 0, 'The file sign-in is missing or exposed')
  _, _, status = Open3.capture3(codex, 'login', 'status')
  assert(status.success?, 'Codex did not recognize the copied sign-in')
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
  checked_turn = phase == 'after-reboot'
  if checked_turn
    puts 'Codex recognized the saved sign-in and resumed both conversations after reboot.'
    authenticated_turn(codex)
  end
  File.write(result, JSON.generate(phase: phase, boot: boot, ok: true, signedIn: true, authenticatedTurn: checked_turn))
rescue StandardError => error
  File.write(result, JSON.generate(phase: phase, boot: boot, ok: false, signedIn: !!checked_turn,
                                   resumedBoth: !!checked_turn, authenticatedTurn: false, error: error.message))
  warn error.message
  exit 1
end
