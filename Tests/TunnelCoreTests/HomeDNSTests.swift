import Foundation
import Testing
@testable import TunnelCore

// Exercise the actual programs embedded in the SSH command. Replace all
// command execution and DNS calls before invoking their entry points.
private func simulate(_ script: String) async throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = ["-I", "-c", script]
    let data = try await CommandOutput.read(process, failure: "Home DNS simulation failed")
    #expect(data == Data("passed\n".utf8))
}

private let harness = """
__name__ = 'simulation'
""" + "\n" + HomeRelay.dnsRepair + "\n" + #"""
import tempfile
time.sleep = lambda _: None
writes = []
def fake(*args):
    global dns, current
    if args[0] == '/sbin/route':
        return 'interface: en0\n'
    if args[0] == '/usr/sbin/scutil':
        default = '100.100.100.100' if overlay else '192.0.2.1'
        return ('resolver #1\n nameserver[0] : ' + default +
                '\nresolver #2\n nameserver[0] : 192.0.2.1\n if_index : 5 (en0)\n')
    if args[0] == '/usr/bin/dig':
        if args[1] == '@192.0.2.1':
            return '1.1.1.1' if physical else ''
        assert args[1] == '@100.100.100.100'
        if writes and '+short' in args:
            return '1.1.1.1' if recovered else ''
        if not writes and response == 'timeout':
            raise subprocess.CalledProcessError(9, args)
        return 'status: ' + ('NOERROR' if writes else response) + ','
    assert args[0] == TS
    if args[1] == 'status':
        return json.dumps({'Self': {'ID': current}, 'Peer': {}, 'BackendState': 'Running',
                           'ExitNodeStatus': {'ID': 'other'} if exit_selected else None})
    if args[1] == 'dns':
        return json.dumps({'TailscaleDNS': dns})
    assert args[1] == 'set' and current == 'home'
    writes.append(args[2])
    if args[2] == '--accept-dns=false':
        dns = False
        if switch_profile:
            current = 'different'
        if lose_reply:
            raise subprocess.TimeoutExpired(args, 3)
    else:
        assert args[2] == '--accept-dns=true'
        if fail_restore:
            raise OSError()
        dns = True
    return ''
run = fake
current, dns, physical, overlay, response = 'home', True, True, True, 'timeout'
recovered = True
exit_selected = switch_profile = lose_reply = fail_restore = False
def attempt():
    with tempfile.TemporaryFile() as f:
        return refresh('home', f.fileno())
"""# + "\n"

@Test func homeDNSRepairRequiresPositiveEvidence() async throws {
    try await simulate(harness + #"""
for option in ('physical', 'overlay', 'dns'):
    globals()[option] = False
    assert attempt() == 1
    globals()[option] = True
exit_selected = True
assert attempt() == 1
exit_selected = False
current = 'different'
assert attempt() == 1
current = 'home'
for response in ('REFUSED', 'NXDOMAIN', 'NOERROR'):
    assert attempt() == 1
assert writes == []
print('passed')
"""#)
}

@Test func homeDNSLostReplyStillRestoresAndRateLimits() async throws {
    try await simulate(harness + #"""
lose_reply = True
with tempfile.TemporaryFile() as f:
    assert refresh('home', f.fileno()) == 0
    assert dns is True
    assert writes == ['--accept-dns=false', '--accept-dns=true']
    writes.clear()
    assert refresh('home', f.fileno()) == 1
    assert not writes
print('passed')
"""#)
}

@Test func homeDNSRestoredPreferenceAloneDoesNotProveRecovery() async throws {
    try await simulate(harness + #"""
recovered = False
assert attempt() == 1
assert dns is True
assert writes == ['--accept-dns=false', '--accept-dns=true']
print('passed')
"""#)
}

@Test func homeDNSRepairNeverRestoresAnotherProfile() async throws {
    try await simulate(harness + #"""
switch_profile = True
assert attempt() == 2
assert writes == ['--accept-dns=false']
assert current == 'different'
print('passed')
"""#)
}

@Test func homeDNSRepairReportsUnconfirmedRestoration() async throws {
    try await simulate(harness + #"""
fail_restore = True
response = 'SERVFAIL'
assert attempt() == 2
assert writes == ['--accept-dns=false'] + ['--accept-dns=true'] * 3
print('passed')
"""#)
}

@Test func homeDNSChecksCoalesceAndRetryOnlyAfterRecovery() async throws {
    let program = HomeRelay.helper.replacingOccurrences(of: "asyncio.run(main())", with: "")
    try await simulate("import sys\nsys.argv = ['relay', '/unused']\n" + program + "\n" + #"""
calls = []
healthy = [False, False, True, False, False, True]
async def probes():
    return healthy.pop(0)
class Worker:
    async def wait(self):
        await asyncio.sleep(0.05)
        return 0
async def start(*args, **options):
    calls.append(args)
    assert options['start_new_session'] and args[-1] == 'home'
    return Worker()
async def exercise():
    global repair_node
    dns.healthy = probes
    asyncio.create_subprocess_exec = start
    assert not await dns.request()
    assert not calls and dns.state == b'-'
    dns.next_check = 0
    repair_node = 'home'
    assert not await dns.request()
    assert not calls and dns.state == b'+'
    dns.next_check = 0
    loop = asyncio.get_running_loop()
    async def stuck(*args, **options):
        raise socket.gaierror()
    loop.getaddrinfo = stuck
    socket.getaddrinfo = lambda *args: ['recovered']
    clients = [asyncio.create_task(resolve('www.invalid.')) for _ in range(6)]
    await asyncio.sleep(0.05)
    clients[0].cancel()
    answers = await asyncio.gather(*clients, return_exceptions=True)
    assert isinstance(answers[0], asyncio.CancelledError)
    assert answers[1:] == [['recovered']] * 5
    assert len(calls) == 1 and dns.state == b'+'
    assert dns.sequence == 1 and dns.outcome == 1
    assert not await dns.request()
    assert not healthy
asyncio.run(exercise())
print('passed')
"""#)
}

@Test func homeDNSAuthorizationRequiresThePrivateSSHInput() async throws {
    let program = HomeRelay.helper.replacingOccurrences(of: "asyncio.run(main())", with: "")
        .replacingOccurrences(of: "print('ready')", with: "pass")
    try await simulate("import sys\nsys.argv = ['relay', '/unused']\n" + program + "\n" + #"""
import tempfile
async def exercise():
    global path
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, 'private', 'socket')
        source, control = os.pipe()
        os.dup2(source, 0)
        os.close(source)
        async def healthy():
            return True
        dns.healthy = healthy
        task = asyncio.create_task(main())
        for _ in range(100):
            if dns.state == b'+':
                break
            await asyncio.sleep(0.01)
        reader, writer = await asyncio.open_unix_connection(path)
        writer.write(b'?\n')
        await writer.drain()
        assert await reader.readexactly(3) == b'+\x00\x00'
        writer.close()
        assert repair_node is None
        os.write(control, b'home-')
        await asyncio.sleep(0.05)
        assert repair_node is None
        os.write(control, b'id\n')
        await asyncio.sleep(0.05)
        assert repair_node == 'home-id'
        os.close(control)
        await asyncio.wait_for(task, 2)
        assert not os.path.exists(path)
asyncio.run(exercise())
print('passed')
"""#)
}
