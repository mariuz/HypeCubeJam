# Checks a published web build on its live host (GitHub Pages) against the build's own file list, so that a broken
# publish is found right after the push and not days later by a player (devlog item 46: git's core.autocrlf stored
# the engine .js with LF, 2 bytes short, and the page refused to start from 24 Nov 16:13 until the next morning).
#
#   python -I docs\tools\check_pages_live.py [--base URL] [--local DIR] [--all]
#
# 1. Downloads <base>wasm-cache.json (the list the service worker checks every file against).
# 2. For each listed entry that is text (.js .json .ini .txt .html .css ...) downloads the file and compares its
#    size and sha1 with the list - that is where a line-end conversion breaks the game. With --all every listed file
#    is checked, and a split .wasm part by part (about 262 MB for 0.23.0).
# 3. With --local (the folder that was published, normally PackagedWeb\GitHubPages): the live wasm-cache.json must
#    be byte for byte the local one, and every text file of the folder that is not in the list (index.html, sw.js,
#    the wasm-*.js, _headers, ...) must be byte for byte the local file too.
# Every request carries a fresh ?check=<time> query so the CDN's cache (max-age=600) does not answer with an old copy.
#
# Exit code: 0 all match, 1 any difference or missing file, 2 bad usage / the list could not be read.
import argparse
import hashlib
import json
import os
import sys
import time
import urllib.error
import urllib.request

DEFAULT_BASE = 'https://mariuz.github.io/HypeCubeJam/'
TEXT_EXTENSIONS = {'.js', '.mjs', '.json', '.ini', '.txt', '.html', '.htm', '.css', '.xml', '.csv', '.md', '.svg',
                   '.webmanifest', '.map'}
TEXT_NAMES = {'_headers', '_redirects', '.nojekyll', '.gitattributes'}
NONCE = str(int(time.time()))


def is_text(path):
    name = path.replace('\\', '/').rsplit('/', 1)[-1]
    return name in TEXT_NAMES or os.path.splitext(name)[1].lower() in TEXT_EXTENSIONS


def fetch(base, url):
    """Returns (status, bytes or None). status is the HTTP code, or a short text for a network error."""
    full = base + url.lstrip('/') + ('&' if '?' in url else '?') + 'check=' + NONCE
    request = urllib.request.Request(full, headers={'User-Agent': 'pages-live-check/1.0', 'Cache-Control': 'no-cache'})
    for attempt in range(3):
        try:
            with urllib.request.urlopen(request, timeout=120) as response:
                return response.status, response.read()
        except urllib.error.HTTPError as error:
            # a 5xx from the CDN can be passing (item 46's 502); a 404 is an answer
            if error.code < 500 or attempt == 2:
                return error.code, None
        except (urllib.error.URLError, TimeoutError, OSError) as error:
            if attempt == 2:
                return 'network error: %s' % getattr(error, 'reason', error), None
        time.sleep(2 * (attempt + 1))
    return 'no answer', None


def describe(data):
    return '%d bytes, sha1 %s' % (len(data), hashlib.sha1(data).hexdigest())


def main():
    parser = argparse.ArgumentParser(description='Compare a live web build with its wasm-cache.json (and a local folder).')
    parser.add_argument('--base', default=DEFAULT_BASE, help='site URL ending in / (default %(default)s)')
    parser.add_argument('--local', help='the folder that was published, to compare unlisted files byte for byte')
    parser.add_argument('--all', action='store_true', help='check every listed file, also the large binaries')
    args = parser.parse_args()
    base = args.base if args.base.endswith('/') else args.base + '/'

    status, raw = fetch(base, 'wasm-cache.json')
    if raw is None:
        print('FAILED: %swasm-cache.json: %s' % (base, status))
        return 2
    try:
        entries = [entry for entry in json.loads(raw.decode('utf-8')) if isinstance(entry, dict) and 'url' in entry]
    except (ValueError, UnicodeDecodeError) as error:
        print('FAILED: wasm-cache.json is not a JSON list: %s' % error)
        return 2

    problems = []
    checked = 0
    downloaded = 0

    def check(url, size, sha1):
        nonlocal checked, downloaded
        status, data = fetch(base, url)
        checked += 1
        if data is None:
            problems.append('%s: HTTP %s (the list says %d bytes)' % (url, status, size))
            return
        downloaded += len(data)
        if len(data) != size or hashlib.sha1(data).hexdigest() != sha1:
            problems.append('%s: live %s; the list says %d bytes, sha1 %s' % (url, describe(data), size, sha1))

    for entry in entries:
        url = entry['url']
        if not (args.all or is_text(url)):
            continue
        if entry.get('parts'):
            for part in entry['parts']:
                check(part['url'], part['size'], part['sha1'])
        else:
            check(url, entry['size'], entry['sha1'])

    if args.local:
        local = os.path.abspath(args.local)
        listed = {entry['url'] for entry in entries}
        local_list = os.path.join(local, 'wasm-cache.json')
        if not os.path.isfile(local_list):
            print('FAILED: no wasm-cache.json in ' + local)
            return 2
        with open(local_list, 'rb') as handle:
            if handle.read() != raw:
                problems.append('wasm-cache.json: live %s differs from the local file' % describe(raw))
        for folder, dirs, names in os.walk(local):
            dirs[:] = [d for d in dirs if d != '.git']
            for name in names:
                path = os.path.join(folder, name)
                url = os.path.relpath(path, local).replace(os.sep, '/')
                if url == 'wasm-cache.json' or url in listed or not is_text(url):
                    continue
                if url in ('.gitattributes', '.nojekyll'):
                    continue  # read by git / by Pages itself, not served
                with open(path, 'rb') as handle:
                    want = handle.read()
                status, data = fetch(base, url)
                checked += 1
                if data is None:
                    problems.append('%s: HTTP %s (local %s)' % (url, status, describe(want)))
                elif data != want:
                    downloaded += len(data)
                    problems.append('%s: live %s; local %s' % (url, describe(data), describe(want)))
                else:
                    downloaded += len(data)

    print('%s: %d listed entries, %d files checked, %.1f MB downloaded' % (base, len(entries), checked, downloaded / 1e6))
    if problems:
        for line in problems:
            print('  MISMATCH ' + line)
        print('PAGES CHECK FAILED (%d problem(s))' % len(problems))
        return 1
    print('PAGES CHECK OK')
    return 0


if __name__ == '__main__':
    sys.exit(main())
