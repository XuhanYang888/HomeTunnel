/// One byte on the private SSH health channel. A working forward and a
/// working resolver are separate signals. Keep forwarding during a repair.
public enum HomeDNS: UInt8, Sendable {
    case ready = 43          // +
    case checking = 63       // ?
    case unavailable = 45    // -
    case repairing = 126     // ~
    case restoreFailed = 33  // !
}

extension HomeRelay {
    // Run the short transaction in its own session on the home Mac. Losing
    // SSH after the first write must not cancel the matching restore.
    static let dnsRepair = #"""
import fcntl, hashlib, ipaddress, json, os, re, stat, subprocess, sys, time

TS = '/Applications/Tailscale.app/Contents/MacOS/Tailscale'
FORWARDERS = {'100.100.100.100', 'fd7a:115c:a1e0::53'}
ENV = {'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'HOME': os.path.expanduser('~'),
       'TAILSCALE_BE_CLI': '1', 'LC_ALL': 'C'}

def run(*args):
    return subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, timeout=3, env=ENV,
                          check=True, text=True).stdout

def same_node(node, idle=False):
    report = json.loads(run(TS, 'status', '--json'))
    if not node or report['Self']['ID'] != node or report['BackendState'] != 'Running':
        return False
    if idle and (report.get('ExitNodeStatus') or
                 any(p.get('ExitNode') for p in report['Peer'].values())):
        return False
    return True

def enabled():
    value = json.loads(run(TS, 'dns', 'status', '--json'))['TailscaleDNS']
    if type(value) is not bool:
        raise ValueError()
    return value

def servers():
    # Only compare the default resolver and the current physical interface.
    route = run('/sbin/route', '-n', 'get', 'default')
    interface = re.search(r'interface:\s+(en[0-9]+)\s', route)
    if not interface:
        return [], []
    default, physical = None, []
    for block in run('/usr/sbin/scutil', '--dns').split('resolver #')[1:]:
        if re.search(r'^\s*domain\s*:', block, re.M):
            continue
        addresses = re.findall(r'nameserver\[\d+\]\s*:\s*(\S+)', block)
        if not addresses:
            continue
        if default is None:
            default = addresses
        if '(' + interface[1] + ')' in block:
            physical = addresses
    return default or [], physical

def answers(address, host):
    try:
        result = run('/usr/bin/dig', '@' + address, '+time=1', '+tries=1', '+short', host, 'A')
        return any(ipaddress.ip_address(s).is_global for s in result.splitlines()
                   if re.fullmatch(r'[0-9.]+', s))
    except (OSError, ValueError, subprocess.SubprocessError):
        return False

def physical_works():
    default, physical = servers()
    if not default or not set(default).issubset(FORWARDERS):
        return False
    # A direct answer from the existing physical service distinguishes a
    # broken overlay resolver from loss of the home's internet connection.
    for address in physical[:2]:
        ip = ipaddress.ip_address(address)
        if address in FORWARDERS or ip.is_loopback or ip.is_unspecified or ip.is_multicast:
            continue
        if answers(address, 'www.apple.com.'):
            return True
    return False

def stalled():
    # Refusals and negative answers are DNS policy, not a stalled forwarder.
    for host in ('www.apple.com.', 'www.wikipedia.org.'):
        try:
            result = run('/usr/bin/dig', '@100.100.100.100', '+time=1', '+tries=1', host, 'A')
            if 'status: SERVFAIL,' not in result:
                return False
        except subprocess.CalledProcessError as error:
            if error.returncode != 9:  # dig received no reply
                return False
    return True

def restore(node):
    # A command may have changed the preference even if its reply was lost.
    # Restore only on the original profile. Never select an account or exit.
    for pause in (0, 0.5, 1.5):
        time.sleep(pause)
        try:
            if not same_node(node):
                continue
            if not enabled():
                if not same_node(node):
                    continue
                run(TS, 'set', '--accept-dns=true')
            if enabled() and same_node(node):
                return True
        except Exception:
            pass
    return False

def refresh(node, lock):
    if not same_node(node, idle=True) or not enabled():
        return 1
    # Lock and cooldown span relay restarts and multiple laptops using
    # this SSH login. No hostname or request data goes into this file.
    if os.fstat(lock).st_size and time.time() - os.fstat(lock).st_mtime < 600:
        return 1
    if not physical_works() or not stalled():
        return 1
    default, _ = servers()
    if not default or not set(default).issubset(FORWARDERS):
        return 1
    if not enabled() or not same_node(node, idle=True) or os.getppid() == 1:
        return 1
    os.write(lock, b'1')
    try:
        try:
            run(TS, 'set', '--accept-dns=false')
        except (OSError, subprocess.SubprocessError):
            pass
        time.sleep(1.5)
    finally:
        restored = restore(node)
    if not restored:
        return 2
    # Do not treat a saved preference alone as proof of a recovered resolver.
    time.sleep(1)
    default, _ = servers()
    if not default or not set(default).issubset(FORWARDERS):
        return 1
    return 0 if any(answers('100.100.100.100', host)
                    for host in ('www.apple.com.', 'www.wikipedia.org.')) else 1

def repair(node):
    binary = os.stat(TS)
    if not stat.S_ISREG(binary.st_mode) or binary.st_mode & 0o022 or binary.st_uid not in (0, os.getuid()):
        return 1
    folder = os.path.expanduser('~/Library/Caches/app.hometunnel.mac')
    os.makedirs(folder, mode=0o700, exist_ok=True)
    directory = os.lstat(folder)
    if not stat.S_ISDIR(directory.st_mode) or directory.st_uid != os.getuid() or directory.st_mode & 0o077:
        return 1
    path = os.path.join(folder, 'dns-' + hashlib.sha256(node.encode()).hexdigest())
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 1:
            return 1
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return refresh(node, fd)
    finally:
        os.close(fd)

if __name__ == '__main__':
    sys.exit(repair(sys.argv[1]))
"""#
}
