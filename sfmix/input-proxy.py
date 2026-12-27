#!/usr/bin/env python3
"""Record every file an image build downloads, or replay a recorded set.

  input-proxy.py record <dir>   fetch from upstream on a miss, keep a copy
  input-proxy.py replay <dir>   serve only recorded files; anything else is a 404

Speaks plain HTTP proxy requests on 127.0.0.1:3142. Files are stored unmodified as
<dir>/<host>/<path>, so apt still verifies upstream's own signatures on replay. Within one
recording each URL is fetched once, which also keeps the mirrors from changing mid-build.
"""
import email.utils
import os
import sys
import tempfile
import threading
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import unquote, urlsplit

# host -> scheme used towards upstream
HOSTS = {
    'deb.debian.org': 'http',
    'packages.vyos.net': 'https',
    'download.db-ip.com': 'https',
}
CHUNK = 1 << 18

mode, root = sys.argv[1], Path(sys.argv[2])
if mode not in ('record', 'replay'):
    sys.exit(__doc__)
locks = {}
locks_guard = threading.Lock()


def log(message):
    print(f'input-proxy: {message}', file=sys.stderr, flush=True)


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *_):
        pass

    def fail(self, code, reason):
        log(f'{code} {self.path}: {reason}')
        self.send_response(code)
        self.send_header('Content-Length', '0')
        self.end_headers()

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        url = urlsplit(self.path)
        path = unquote(url.path)
        if url.hostname not in HOSTS or url.query or '..' in path.split('/'):
            return self.fail(403, 'not an expected build input')

        target = root / url.hostname / path.lstrip('/')
        with locks_guard:
            lock = locks.setdefault(target, threading.Lock())
        with lock:
            if not target.is_file():
                if mode == 'replay':
                    return self.fail(404, 'not recorded')
                try:
                    self.fetch(url, target)
                except urllib.error.HTTPError as e:
                    return self.fail(404 if e.code == 404 else 502, f'upstream said {e.code}')
                except OSError as e:
                    return self.fail(502, str(e))
        self.send(target)

    def fetch(self, url, target):
        request = urllib.request.Request(
            f'{HOSTS[url.hostname]}://{url.netloc}{url.path}',
            headers={'User-Agent': 'build-input-proxy/1.0'})
        target.parent.mkdir(parents=True, exist_ok=True)
        with urllib.request.urlopen(request, timeout=60) as response:
            fd, tmp = tempfile.mkstemp(dir=target.parent, prefix='.partial-')
            try:
                size = 0
                with os.fdopen(fd, 'wb') as out:
                    while chunk := response.read(CHUNK):
                        out.write(chunk)
                        size += len(chunk)
                expected = response.headers.get('Content-Length')
                if expected and int(expected) != size:
                    raise OSError(f'truncated: {size} of {expected} bytes')
                modified = response.headers.get('Last-Modified')
                if modified:
                    when = email.utils.parsedate_to_datetime(modified).timestamp()
                    os.utime(tmp, (when, when))
                os.chmod(tmp, 0o644)
                os.rename(tmp, target)
            except BaseException:
                os.unlink(tmp)
                raise

    def send(self, target):
        info = target.stat()
        self.send_response(200)
        self.send_header('Content-Length', str(info.st_size))
        self.send_header('Last-Modified', email.utils.formatdate(info.st_mtime, usegmt=True))
        self.end_headers()
        if self.command == 'HEAD':
            return
        with target.open('rb') as f:
            while chunk := f.read(CHUNK):
                self.wfile.write(chunk)


root.mkdir(parents=True, exist_ok=True)
server = ThreadingHTTPServer(('127.0.0.1', 3142), Handler)
log(f'{mode} {root}')
server.serve_forever()
