"""Run the channel file acceptance test with a fresh loopback-only Podman TS3 fixture.

Run from the repository root with python3 scripts/test-channel-files.py.
Override OPENTS_TS3_TEST_IMAGE to use another local TS3 image with the same layout.
"""
import json
import os
from pathlib import Path
import re
import secrets
import select
import selectors
import socketserver
import socket
import subprocess
import sys
import threading
import time
import uuid

image = os.environ.get('OPENTS_TS3_TEST_IMAGE', 'localhost/opents-qa-teamspeak:3.13.9')
root = Path(__file__).resolve().parents[1]
last_command = 0.0
name = 'opents-channel-files-' + uuid.uuid4().hex[:8]
password = secrets.token_hex(16)

def podman(*args):
    env = {**os.environ, 'TS3SERVER_SERVERADMIN_PASSWORD': password}
    return subprocess.check_output(['podman', *args], cwd=root, text=True, env=env,
                                   stderr=subprocess.STDOUT, timeout=45).strip()

def command(query, cmd, allowed=(0,)):
    global last_command
    time.sleep(max(0, 1.1 - (time.monotonic() - last_command)))
    last_command = time.monotonic()
    query.sendall((cmd + '\n').encode())
    result = b''
    while not re.search(rb'error id=(\d+)[^\r\n]*[\r\n]', result):
        chunk = query.recv(8192)
        if not chunk:
            raise RuntimeError('ServerQuery disconnected')
        result += chunk
    code = int(re.search(rb'error id=(\d+)', result)[1])
    if code not in allowed:
        raise RuntimeError(f'{cmd.split()[0]}: error {code}')
    return result.decode()

def escape(s):
    return s.replace('\\', '\\\\').replace(' ', '\\s').replace('|', '\\p')


class VoiceRelay:
    """Keep the fixture running while dropping both directions of its client UDP traffic."""

    def __init__(self, upstream_port):
        self.upstream = ('127.0.0.1', upstream_port)
        self.listener = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.listener.bind(('127.0.0.1', 0))
        self.port = self.listener.getsockname()[1]
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.listener, selectors.EVENT_READ)
        self.clients = {}
        self.interrupted = threading.Event()
        self.stopped = threading.Event()
        self.dropped = 0
        self.thread = threading.Thread(target=self.forward, daemon=True)
        self.thread.start()

    def forward(self):
        while not self.stopped.is_set():
            for key, _ in self.selector.select(timeout=.2):
                packet, source = key.fileobj.recvfrom(65535)
                if self.interrupted.is_set():
                    self.dropped += 1
                    continue
                if key.fileobj == self.listener:
                    upstream = self.clients.get(source)
                    if upstream is None:
                        upstream = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                        upstream.bind(('127.0.0.1', 0))
                        self.clients[source] = upstream
                        self.selector.register(upstream, selectors.EVENT_READ, source)
                    upstream.sendto(packet, self.upstream)
                elif source == self.upstream:
                    self.listener.sendto(packet, key.data)

    def close(self):
        self.stopped.set()
        self.thread.join()
        self.selector.close()
        for upstream in self.clients.values():
            upstream.close()
        self.listener.close()



class FileRelay(socketserver.ThreadingTCPServer):
    daemon_threads = True

    def __init__(self, upstream_port, voice_relay):
        super().__init__(('127.0.0.1', 0), FileRelayHandler)
        self.upstream_port = upstream_port
        self.voice_relay = voice_relay
        self.cut_next = None
        self.cut = threading.Event()
        self.thread = threading.Thread(target=self.serve_forever, daemon=True)
        self.thread.start()

    def handle_error(self, request, address):
        # The client may close with unread TCP data after a rejected prefix.
        if not isinstance(sys.exc_info()[1], (ConnectionResetError, BrokenPipeError)):
            super().handle_error(request, address)


class FileRelayHandler(socketserver.BaseRequestHandler):
    def handle(self):
        relay = self.server
        cut = relay.cut_next
        relay.cut_next = None
        remaining = 256 * 1024
        with socket.create_connection(('127.0.0.1', relay.upstream_port), timeout=5) as upstream:
            pair = {self.request: upstream, upstream: self.request}
            while True:
                readable, _, _ = select.select(list(pair), [], [], 40)
                if not readable:
                    return
                for source in readable:
                    payload = source.recv(65536)
                    if not payload:
                        if source is upstream:
                            return
                        upstream.shutdown(socket.SHUT_WR)
                        del pair[source]
                        continue
                    if cut and source is upstream:
                        payload = payload[:remaining]
                        remaining -= len(payload)
                    if cut == 'tcp-and-udp' and remaining == 0:
                        relay.voice_relay.interrupted.set()
                        relay.cut.set()
                    pair[source].sendall(payload)
                    if cut and remaining == 0:
                        if cut == 'tcp':
                            return
                        # Leave the data socket paused until the client closes it
                        # on control disconnect or on its read timeout.
                        self.request.settimeout(40)
                        self.request.recv(1)
                        return


def tcp_port():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
        probe.bind(('127.0.0.1', 0))
        return probe.getsockname()[1]


def probe_resume(query, file_port, cid):
    def transfer(action, transfer_id, fields):
        return command(query, f'ftinit{action} clientftfid={transfer_id} name=/protocol-probe.bin '
                              f'cid={cid} cpw= protocol=1 {fields}')

    def open_transfer(reply):
        sock = socket.create_connection(('127.0.0.1', file_port), timeout=5)
        key = re.search(r'ftkey=([^\s]+)', reply)[1]
        escapes = {'v': '\v', 'f': '\f', 't': '\t', 'r': '\r', 'n': '\n', 'p': '|', 's': ' '}
        key = re.sub(r'\\(.)', lambda match: escapes.get(match[1], match[1]), key)
        sock.sendall(key.encode())
        return sock

    # Seed a known partial file so only the resume handshake and data phase
    # are under test here. The relay below tests real network interruption.
    path = f'/var/ts3server/files/virtualserver_1/channel_{cid}/protocol-probe.bin'
    podman('exec', '--user', 'ts3server', name, 'sh', '-c',
           'head -c 65536 /dev/zero > "$1"', 'seed', path)
    content = bytes(65536) + bytes(i % 251 for i in range(65536))
    resumed = transfer('upload', 78, f'size={len(content)} overwrite=0 resume=1')
    matched = re.search(r'seekpos=(\d+)', resumed)
    assert matched and int(matched[1]) == 65536, 'unexpected upload resume offset'
    offset = int(matched[1])
    with open_transfer(resumed) as sock:
        sock.sendall(content[offset:])
        assert sock.recv(1) == b''
    offset_download = transfer('download', 79, 'seekpos=65536')
    announced = int(re.search(r'size=(\d+)', offset_download)[1])
    with open_transfer(offset_download) as sock:
        chunks = []
        while chunk := sock.recv(65536):
            chunks.append(chunk)
    received = b''.join(chunks)
    assert received == content[65536:], (announced, len(received), received[:16])
    print(f'TS3 protocol probe: upload resume offset={offset}; download seek=65536, '
          f'announced size={announced}, actual bytes={len(content) - 65536}', flush=True)


build = subprocess.run(
    ['cargo', 'test', '--manifest-path', 'core/Cargo.toml', '--locked', '--test',
     'live_channel_files', '--no-run', '--message-format=json'],
    cwd=root, check=True, stdout=subprocess.PIPE, text=True,
)
binary = next(
    item['executable'] for item in map(json.loads, build.stdout.splitlines())
    if item.get('target', {}).get('name') == 'live_channel_files' and item.get('executable')
)

with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
    for voice in range(20341, 20361):
        try:
            probe.bind(('127.0.0.1', voice))
            break
        except OSError:
            continue
    else:
        raise RuntimeError('No available loopback UDP port in test range')

port = tcp_port()
file_upstream = tcp_port()

proc = None
query = None
relay = None
files = None
try:
    relay = VoiceRelay(voice)
    files = FileRelay(file_upstream, relay)
    file_port = files.server_address[1]
    podman('run', '-d', '--name', name,
           '-p', f'127.0.0.1:{file_upstream}:{file_port}/tcp',
           '-e', f'TS3SERVER_FILETRANSFER_PORT={file_port}',
           '-p', f'127.0.0.1:{voice}:9987/udp', '-p', f'127.0.0.1:{port}:10011/tcp',
           '-e', 'TS3SERVER_LICENSE=accept', '-e', 'TS3SERVER_SERVERADMIN_PASSWORD', '-e', 'TS3SERVER_QUERY_SKIPBRUTEFORCECHECK=1',
           image)
    print(f'{name} ({image}): voice=127.0.0.1:{voice} query=127.0.0.1:{port} files=127.0.0.1:{file_port}', flush=True)
    startup_deadline = time.monotonic() + 150
    while True:
        try:
            query = socket.create_connection(('127.0.0.1', port), timeout=2)
            banner = b''
            while b'\n\r' not in banner:
                chunk = query.recv(2048)
                if not chunk:
                    raise OSError('no banner')
                banner += chunk
            command(query, 'login serveradmin ' + password)
            command(query, 'use sid=1')
            break
        except (OSError, RuntimeError):
            if query is not None:
                query.close()
                query = None
            if time.monotonic() >= startup_deadline:
                raise RuntimeError('Isolated TS3 did not open ServerQuery')
            time.sleep(.5)
    groups = command(query, 'servergrouplist')
    admin = int(re.search(r'sgid=(\d+) name=Server\\sAdmin type=1', groups)[1])
    guest = int(re.search(r'sgid=(\d+) name=Guest type=1', groups)[1])
    for perm in ('i_ft_needed_file_upload_power', 'i_ft_needed_file_rename_power', 'i_ft_needed_file_delete_power'):
        command(query, f'servergroupaddperm sgid={guest} permsid={perm} permvalue=75 permnegated=0 permskip=0')
    proc = subprocess.Popen([binary, '--ignored', '--nocapture'], cwd=root,
                            env={**os.environ, 'OPENTS_FILE_TEST_SERVER': f'127.0.0.1:{relay.port}'},
                            stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,
                            text=True,bufsize=1)
    before = escape('OpenTS 文件 | QA')
    after = escape('OpenTS 已改名 | QA')
    expectations = {'create-denied':(False,False), 'created':(True,False),
                    'rename-denied':(True,False), 'renamed':(False,True),
                    'delete-denied':(False,True), 'deleted':(False,False)}
    for line in proc.stdout:
        print(line.rstrip(), flush=True)
        if not line.startswith('CHECKPOINT '):
            continue
        _, action, cid = line.split()
        if action == 'grant':
            clients = command(query,'clientlist')
            dbid = int(re.search(r'client_database_id=(\d+) client_nickname=OpenTS-Files-Owner',clients)[1])
            command(query, f'servergroupaddclient sgid={admin} cldbid={dbid}')
            print('ServerQuery granted only the owner Server Admin', flush=True)
        elif action == 'probe-resume':
            probe_resume(query, file_upstream, cid)
        elif action in ('arm-tcp-cut', 'arm-download-cut'):
            files.cut.clear()
            files.cut_next = 'tcp' if action == 'arm-tcp-cut' else 'tcp-and-udp'
        elif action in ('resume-download', 'replace-download'):
            assert files.cut.is_set()
            if action == 'replace-download':
                path = f'/var/ts3server/files/virtualserver_1/channel_{cid}/resume-qa.bin'
                podman('exec', '--user', 'ts3server', name, 'sh', '-c',
                       'printf Z | dd of="$1" bs=1 count=1 conv=notrunc', 'replace', path)
            relay.interrupted.clear()
        elif action == 'restart':
            command(query, 'use sid=0')
            command(query, 'serverstop sid=1')
            command(query, 'serverstart sid=1')
            command(query, 'use sid=1')
            info = command(query, 'serverinfo')
            assert 'virtualserver_status=online' in info, info
            print('ServerQuery verified virtual server online after restart', flush=True)
        elif action == 'pause':
            relay.interrupted.set()
        elif action == 'resume':
            relay.interrupted.clear()
            assert relay.dropped > 0
            print(f'Restored loopback transport after dropping {relay.dropped} UDP packets', flush=True)
        elif action in ('before-restart', 'after-restart', 'after-network-reconnect', 'after-network-loss'):
            listing = command(query, f'ftgetfilelist cid={cid} cpw= path=/', (0, 1281))
            assert ('name=OpenTS\\srecovery\\sQA ' in listing) == (action == 'before-restart'), listing
            assert ('name=OpenTS\\srecovered\\sQA ' in listing) == (action in ('after-restart', 'after-network-reconnect')), listing
            print(f'Independent ServerQuery {action}: verified', flush=True)
        elif action in ('nested', 'file-renamed', 'file-deleted'):
            listing = command(query, f'ftgetfilelist cid={cid} cpw= path=/{before}')
            assert 'name=Nested ' in listing, listing
            if action == 'nested':
                folder = f'/var/ts3server/files/virtualserver_1/channel_{cid}/OpenTS 文件 | QA'
                podman('exec', '--user', 'ts3server', name, 'touch', f'{folder}/seed.txt')
            assert ('name=renamed.txt ' in listing) == (action == 'file-renamed'), listing
            assert 'name=seed.txt ' not in listing, listing
            print(f'Independent ServerQuery {action}: verified', flush=True)
        else:
            listing = command(query, f'ftgetfilelist cid={cid} cpw= path=/', (0,1281))
            actual = ('name='+before+' ' in listing, 'name='+after+' ' in listing)
            print(f'Independent ServerQuery {action}: {actual}', flush=True)
            assert actual == expectations[action], listing
        proc.stdin.write('\n')
        proc.stdin.flush()
    if proc.wait(timeout=10) != 0:
        raise RuntimeError('Live channel files test failed')
finally:
    if query is not None:
        query.close()
    if proc is not None and proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
    if files is not None:
        files.shutdown()
        files.server_close()
    if relay is not None:
        relay.close()
    podman('rm', '--ignore', '-f', '-v', name)
