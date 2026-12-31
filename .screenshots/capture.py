#!/usr/bin/env python3
"""Captures App Store screenshots on every supported device. See README.md.

    capture.py ios   --build DIR --out DIR NAME=UDID ...
    capture.py tv    --app APP   --out DIR NAME=UDID ...
    capture.py watch --app APP   --out DIR NAME=UDID ...
    capture.py vision --app APP  --out DIR NAME=UDID ...
    capture.py mac   --app APP   --out DIR
    capture.py serve

Content comes only from fixtures/. TV and Watch read it from a server on localhost.
"""
import argparse, http.server, json, os, pathlib, re, shutil, struct, subprocess, sys, tempfile, threading, time
from datetime import datetime, timedelta, timezone
from email.utils import format_datetime
from xml.sax.saxutils import escape, quoteattr

HERE = pathlib.Path(__file__).resolve().parent
FIXTURES = HERE / "fixtures"
LOCALES = ["en-US", "de-DE", "fr-FR"]
BUNDLE = "de.holgerkrupp.PodcastClient.screenshots"
PORT = int(os.environ.get("SCREENSHOT_PORT", "8765"))
BASE = f"http://localhost:{PORT}"
NOW = datetime.now(timezone.utc).replace(microsecond=0)

SCREENS = {
    "ios": ["inbox", "queue", "library", "player", "player-chapters", "player-transcript"],
    "vision": ["queue", "inbox", "library", "player"],
    "tv": ["up-next", "library", "podcast", "episode", "player"],
    "mac": ["queue", "inbox", "library", "player"],
    "watch": ["player", "playlist", "inbox"],
}


def library(locale):
    return json.loads((FIXTURES / locale / "library.json").read_text())


def published(episode):
    return NOW - timedelta(hours=episode["ageHours"])


def audio_url(episode):
    return f"{BASE}/audio/{episode['id']}/{int(episode['durationSeconds'])}.wav"


def queue(locale):
    """(podcast, episode) in Up Next order."""
    items = [(p, e) for p in library(locale)["podcasts"] for e in p["episodes"] if "queuePosition" in e]
    return sorted(items, key=lambda item: item[1]["queuePosition"])


# MARK: Fixture server

def feed(locale, podcast):
    art = f"{BASE}/{podcast['artworkFile']}"
    items = []
    for e in podcast["episodes"]:
        chapters = "".join(
            f"<psc:chapter start=\"{timedelta(seconds=int(c['startSeconds']))}\" title={quoteattr(c['title'])}/>"
            for c in e.get("chapters", []))
        items.append(
            f"<item><title>{escape(e['title'])}</title><guid isPermaLink=\"false\">{e['id']}</guid>"
            f"<description>{escape(e['summary'])}</description><pubDate>{format_datetime(published(e))}</pubDate>"
            f"<itunes:duration>{int(e['durationSeconds'])}</itunes:duration>"
            f"<enclosure url=\"{audio_url(e)}\" type=\"audio/wav\" length=\"1\"/>"
            + (f"<itunes:image href=\"{BASE}/{e['artworkFile']}\"/>" if "artworkFile" in e else "")
            + (f"<podcast:transcript url=\"{BASE}/{locale}/transcript/{e['id']}.vtt\" type=\"text/vtt\"/>" if e.get("transcript") else "")
            + (f"<psc:chapters version=\"1.2\">{chapters}</psc:chapters>" if chapters else "") + "</item>")
    return (
        '<?xml version="1.0" encoding="UTF-8"?><rss version="2.0" '
        'xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd" xmlns:psc="http://podlove.org/simple-chapters" '
        'xmlns:podcast="https://podcastindex.org/namespace/1.0">'
        f"<channel><title>{escape(podcast['title'])}</title><itunes:author>{escape(podcast['author'])}</itunes:author>"
        f"<description>{escape(podcast['summary'])}</description><language>{locale}</language>"
        f"<itunes:image href=\"{art}\"/>{''.join(items)}</channel></rss>").encode()


def transcript(locale, episode_id):
    """The episode's transcript as WebVTT."""
    def stamp(seconds):
        return f"{int(seconds // 3600):02}:{int(seconds // 60 % 60):02}:{seconds % 60:06.3f}"
    for p in library(locale)["podcasts"]:
        for e in p["episodes"]:
            if e["id"] == episode_id:
                cues = [f"{stamp(l['startSeconds'])} --> {stamp(l['endSeconds'])}\n<v {l['speaker']}>{l['text']}\n"
                        for l in e.get("transcript", [])]
                return ("WEBVTT\n\n" + "\n".join(cues)).encode()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        path = self.path.split("?")[0]
        if m := re.fullmatch(r"/([a-z]{2}-[A-Z]{2})/([\w-]+)\.xml", path):
            for p in library(m[1])["podcasts"] if m[1] in LOCALES else []:
                if p["id"] == m[2]:
                    return self.reply(feed(m[1], p), "application/rss+xml")
        elif (m := re.fullmatch(r"/([a-z]{2}-[A-Z]{2})/transcript/([\w-]+)\.vtt", path)) and m[1] in LOCALES:
            if body := transcript(m[1], m[2]):
                return self.reply(body, "text/vtt")
        elif m := re.fullmatch(r"/([a-z]{2}-[A-Z]{2})/artwork/([\w-]+\.png)", path):
            file = FIXTURES / m[1] / "artwork" / m[2]
            if file.exists():
                return self.reply(file.read_bytes(), "image/png")
        elif m := re.fullmatch(r"/audio/[\w-]+/(\d+)\.wav", path):
            return self.reply(silence(int(m[1])), "audio/wav")
        self.send_error(404)

    def reply(self, body, kind):
        total, start, end, status = len(body), 0, len(body) - 1, 200
        # AVPlayer only plays from servers that support ranges.
        if m := re.fullmatch(r"bytes=(\d+)-(\d*)", self.headers.get("Range", "")):
            start, status = int(m[1]), 206
            end = min(int(m[2]), end) if m[2] else end
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(end - start + 1))
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
        self.end_headers()
        if self.command != "HEAD":
            try:
                self.wfile.write(body[start:end + 1])
            except (BrokenPipeError, ConnectionResetError):
                pass


def silence(seconds):
    """Silent 8 kHz mono WAV."""
    count = seconds * 8000
    return (b"RIFF" + struct.pack("<I", 36 + count) + b"WAVEfmt " + struct.pack("<IHHIIHH", 16, 1, 1, 8000, 8000, 1, 8)
            + b"data" + struct.pack("<I", count) + b"\x80" * count)


def serve():
    server = http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    server.daemon_threads = True
    server.handle_error = lambda request, address: None  # Clients drop connections when the app quits.
    threading.Thread(target=server.serve_forever, daemon=True).start()


# MARK: Simulators

def simctl(*args, check=True, env=None):
    result = subprocess.run(["xcrun", "simctl", *args], capture_output=True, text=True, env=env)
    if check and result.returncode:
        raise RuntimeError(f"simctl {' '.join(args)[:200]} failed: {result.stderr.strip()}")
    return result.stdout


def boot(udid):
    simctl("boot", udid, check=False)
    simctl("bootstatus", udid, "-b")


def settled_shot(udid, path, minimum, timeout=40):
    """Waits until two frames in a row are identical, so nothing is still loading or animating."""
    time.sleep(minimum)
    previous, deadline = None, time.time() + timeout
    while True:
        simctl("io", udid, "screenshot", "--type=png", str(path))
        current = path.read_bytes()
        if current == previous:
            return True
        if time.time() > deadline:
            return False
        previous = current
        time.sleep(1)


def launch(udid, bundle, locale, arguments=(), environment=None):
    env = dict(os.environ, **{f"SIMCTL_CHILD_{k}": v for k, v in (environment or {}).items()})
    # Relaunching while the old process is still quitting can end on the home screen.
    simctl("terminate", udid, bundle, check=False)
    time.sleep(2)
    simctl("launch", udid, bundle, "-AppleLanguages", f"({locale[:2]})",
           "-AppleLocale", locale.replace("-", "_"), *arguments, env=env)


def target_path(out, name, locale, index, screen):
    folder = out / name / locale
    folder.mkdir(parents=True, exist_ok=True)
    return folder / f"{index:02d}-{screen}.png"


def wait_for_new_shell(udid, timeout=40):
    """Without a working audio output on the Mac, the visionOS window server restarts every half
    minute and takes the app with it. Right after a restart there is time for one picture."""
    def shell():
        listing = simctl("spawn", udid, "launchctl", "list", check=False)
        return next((line.split()[0] for line in listing.splitlines() if line.endswith("com.apple.backboardd")), None)
    before, deadline = shell(), time.time() + timeout
    while time.time() < deadline and shell() in (before, None, "-"):
        time.sleep(1)
    time.sleep(3)


def capture_with_simctl(platform, name, udid, options, start):
    """`start(locale, screen)` launches the app on a screen."""
    failures = []
    if platform == "vision":
        # Blurred artwork is cached on disk; without this the first pictures show the placeholder.
        start(udid, options.locales[0], options.screens[0])
        time.sleep(30)
    for locale in options.locales:
        for screen in options.screens:
            path = target_path(options.out, name, locale, SCREENS[platform].index(screen) + 1, screen)
            for attempt in range(4):
                if attempt:
                    wait_for_new_shell(udid)
                problem = None
                try:
                    start(udid, locale, screen)
                    if not settled_shot(udid, path, options.settle):
                        problem = "still changing"
                    if f"UIKitApplication:{BUNDLE}" not in simctl("spawn", udid, "launchctl", "list"):
                        problem = "the app is not running"
                    elif path.stat().st_size < (60_000 if platform == "watch" else 400_000):
                        problem = "the picture is blank"  # Real screens are far larger.
                except RuntimeError as error:
                    problem = str(error).splitlines()[0]
                if problem is None:
                    break
                path.unlink(missing_ok=True)  # Never leave a wrong picture among the good ones.
            print(f"{name} {locale} {screen}: {problem or 'ok'} (attempt {attempt + 1})", flush=True)
            if problem:
                failures.append(f"{name}/{locale}/{screen}")
    return failures


def start_tv(udid, locale, screen):
    feeds = [f"{BASE}/{locale}/{p['id']}.xml" for p in library(locale)["podcasts"]]
    entries = [f"{BASE}/{locale}/{p['id']}.xml|{e['id']}" for p, e in queue(locale)]
    position = queue(locale)[0][1]["playPositionSeconds"]
    launch(udid, BUNDLE, locale, environment={
        "UPNEXT_TV_SAMPLE": "1", "UPNEXT_TV_SAMPLE_FEEDS": ",".join(feeds), "UPNEXT_TV_SAMPLE_QUEUE": ",".join(entries),
        "UPNEXT_TV_SAMPLE_POSITION": str(position), "UPNEXT_TV_SCREEN": screen})


def watch_snapshot(locale):
    def date(value):
        return value.strftime("%Y-%m-%dT%H:%M:%SZ")

    def episode(p, e):
        starts = [c["startSeconds"] for c in e.get("chapters", [])] + [e["durationSeconds"]]
        return {
            "episodeURL": audio_url(e), "audioURL": audio_url(e), "podcastFeedURL": f"{BASE}/{locale}/{p['id']}.xml",
            "title": e["title"], "subtitle": e["summary"], "podcastTitle": p["title"], "publishDate": date(published(e)),
            "duration": e["durationSeconds"], "imageURL": f"{BASE}/{p['artworkFile']}", "phoneHasLocalFile": False,
            "fileSize": int(e["durationSeconds"]) * 8000 + 44, "playPosition": e.get("playPositionSeconds"),
            "chapters": [{"id": f"{e['id']}-{i}", "title": c["title"], "start": c["startSeconds"],
                          "duration": starts[i + 1] - c["startSeconds"], "shouldPlay": not c.get("skipped", False)}
                         for i, c in enumerate(e.get("chapters", []))],
        }
    inbox = [(p, e) for p in library(locale)["podcasts"] for e in p["episodes"] if e.get("inbox")]
    inbox.sort(key=lambda item: item[1]["ageHours"])
    current = queue(locale)[0][1]
    return {
        "generatedAt": date(NOW), "playlist": [episode(p, e) for p, e in queue(locale)],
        "inbox": [episode(p, e) for p, e in inbox],
        "phonePlaybackState": {
            "generatedAt": date(NOW), "currentEpisodeURL": audio_url(current), "playPosition": current["playPositionSeconds"],
            "duration": current["durationSeconds"], "isPlaying": False, "isBuffering": False, "playbackRate": 1.0},
    }


def start_watch(udid, locale, screen):
    # The argument domain replaces the stored snapshot, so nothing has to be written to the simulator.
    data = json.dumps(watch_snapshot(locale), ensure_ascii=False).encode()
    launch(udid, f"{BUNDLE}.watchkitapp", locale, ["-watch.sync.snapshot", f"<{data.hex()}>"],
           {"UPNEXT_WATCH_SCREEN": screen})


def start_vision(udid, locale, screen):
    launch(udid, BUNDLE, locale, ["-screenshot-mode"], {
        "SCREENSHOT_CONTRACT_VERSION": "1", "SCREENSHOT_SCENARIO_ID": screen, "SCREENSHOT_LOCALE": locale,
        "SCREENSHOT_FIXTURE_DIR": str(FIXTURES)})


def set_language(udid, locale):
    """The status bar follows the simulator's language, not the app's."""
    simctl("spawn", udid, "defaults", "write", "-g", "AppleLanguages", "-array", locale)
    simctl("spawn", udid, "defaults", "write", "-g", "AppleLocale", locale.replace("-", "_"))
    simctl("shutdown", udid)
    boot(udid)


def capture_ios(name, udid, options):
    """One UI-test run per language; the test checks readiness and that nothing used the network."""
    runs = list(pathlib.Path(options.build).glob("Build/Products/*.xctestrun"))
    if len(runs) != 1:
        raise RuntimeError(f"Expected one .xctestrun in {options.build}, found {len(runs)}")
    failures = []
    for locale in options.locales:
        set_language(udid, locale)
        simctl("status_bar", udid, "override", "--time", "9:41", "--batteryState", "charged", "--batteryLevel", "100",
               "--wifiBars", "3", "--cellularBars", "4", check=False)
        with tempfile.TemporaryDirectory() as folder:
            bundle, exported = f"{folder}/run.xcresult", pathlib.Path(folder, "attachments")
            env = dict(os.environ, TEST_RUNNER_SCREENSHOT_MATRIX_SCENARIOS=",".join(options.screens),
                       TEST_RUNNER_SCREENSHOT_MATRIX_LOCALES=locale,
                       TEST_RUNNER_SCREENSHOT_DISPLAY_CLASS=name, TEST_RUNNER_SCREENSHOT_ORIENTATION=options.orientation,
                       TEST_RUNNER_SCREENSHOT_FIXTURE_DIR=str(FIXTURES))
            test = subprocess.run(
                ["xcodebuild", "test-without-building", "-xctestrun", str(runs[0]), "-destination", f"id={udid}",
                 "-only-testing:UpNextUITests/ScreenshotScenarioTests/testCaptureMatrix", "-resultBundlePath", bundle],
                capture_output=True, text=True, env=env)
            subprocess.run(["xcrun", "xcresulttool", "export", "attachments", "--path", bundle, "--output-path", str(exported)],
                           check=True, capture_output=True)
            saved = 0
            for result in json.loads((exported / "manifest.json").read_text()):
                for item in result["attachments"]:
                    m = re.match(r"screenshot--(.+?)--(.+?)--", item["suggestedHumanReadableName"])
                    if m:
                        path = target_path(options.out, name, m[2], SCREENS["ios"].index(m[1]) + 1, m[1])
                        shutil.move(exported / item["exportedFileName"], path)
                        saved += 1
        print(f"{name} {locale}: {saved} of {len(options.screens)} screenshots", flush=True)
        if test.returncode:
            print("\n".join(line for line in test.stdout.splitlines() if "error:" in line)[:3000] or test.stdout[-2000:], flush=True)
            failures.append(f"{name}/{locale}")
    return failures


def capture_mac(options):
    """Runs a sandboxed copy: no iCloud, app group or network, and its own container, so it can
    neither read nor change the library of an installed Up Next."""
    failures = []
    with tempfile.TemporaryDirectory() as folder:
        app = pathlib.Path(folder, "UpNext.app")
        shutil.copytree(options.app, app, symlinks=True)
        shutil.rmtree(app / "Contents/PlugIns", ignore_errors=True)
        shutil.copytree(FIXTURES, app / "Contents/Resources/ScreenshotFixtures")
        entitlements = pathlib.Path(folder, "sandbox.entitlements")
        entitlements.write_text('<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>'
                                "<key>com.apple.security.app-sandbox</key><true/></dict></plist>")
        for code in [*app.glob("Contents/Frameworks/*"), *app.glob("Contents/MacOS/*.dylib")]:
            subprocess.run(["codesign", "--force", "--sign", "-", str(code)], check=True, capture_output=True)
        subprocess.run(["codesign", "--force", "--sign", "-", "--entitlements", str(entitlements), str(app)],
                       check=True, capture_output=True)
        shown = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", str(app)], capture_output=True, text=True).stdout
        if "app-sandbox" not in shown or "application-groups" in shown or "icloud" in shown:
            raise RuntimeError("The copy is not isolated; not starting it")
        helper = pathlib.Path(folder, "mac-window")
        subprocess.run(["xcrun", "swiftc", str(HERE / "mac-window.swift"), "-o", str(helper)], check=True)
        executable = next((app / "Contents/MacOS").glob("UpNext"))
        for locale in options.locales:
            for index, screen in enumerate(options.screens, 1):
                environment = {"SCREENSHOT_CONTRACT_VERSION": "1", "SCREENSHOT_SCENARIO_ID": screen, "SCREENSHOT_LOCALE": locale,
                               "SCREENSHOT_FIXTURE_DIR": str(app / "Contents/Resources/ScreenshotFixtures")}
                process = subprocess.Popen(
                    # AppKit reads "-key value" pairs; a flag without a value would turn the language
                    # into a document to open, and then no window appears.
                    [str(executable), "-screenshot-mode", "YES", "-AppleLanguages", f"({locale[:2]})", "-AppleLocale",
                     locale.replace("-", "_"), "-ApplePersistenceIgnoreState", "YES"],
                    env=dict(os.environ, **environment), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                try:
                    expected, deadline, windows = 2 if screen == "player" else 1, time.time() + 60, []
                    while len(windows) < expected and time.time() < deadline and process.poll() is None:
                        time.sleep(1)
                        windows = [line.split() for line in subprocess.run(
                            [str(helper), "list", str(process.pid)], capture_output=True, text=True).stdout.splitlines()]
                    time.sleep(options.settle)
                    # The player opens in its own, narrower window.
                    windows.sort(key=lambda w: int(w[1]), reverse=screen != "player")
                    if len(windows) < expected:
                        raise RuntimeError(f"found {len(windows)} windows, exit code {process.poll()}")
                    raw = pathlib.Path(folder, "window.png")
                    subprocess.run(["screencapture", "-x", "-o", f"-l{windows[0][0]}", str(raw)], check=True, capture_output=True)
                    path = target_path(options.out, "mac", locale, index, screen)
                    subprocess.run([str(helper), "compose", str(raw), str(path), "2880", "1800"], check=True)
                    print(f"mac {locale} {screen}: ok", flush=True)
                except Exception as error:
                    print(f"mac {locale} {screen}: {error}", flush=True)
                    failures.append(f"mac/{locale}/{screen}")
                finally:
                    process.terminate()
                    process.wait(timeout=20)
    return failures


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("platform", choices=[*SCREENS, "serve"])
    parser.add_argument("devices", nargs="*", metavar="NAME=UDID")
    parser.add_argument("--build", help="derived data of the iOS build-for-testing")
    parser.add_argument("--app", help="built .app")
    parser.add_argument("--out", type=pathlib.Path)
    parser.add_argument("--locales", type=lambda v: v.split(","), default=LOCALES)
    parser.add_argument("--screens", type=lambda v: v.split(","))
    parser.add_argument("--orientation", default="portrait")
    parser.add_argument("--settle", type=float, default=6, help="seconds before the first frame is compared")
    options = parser.parse_args()
    if options.platform == "serve":
        serve()
        threading.Event().wait()
    options.screens = options.screens or SCREENS[options.platform]
    if options.platform in ("tv", "watch"):
        serve()
    devices = [d.split("=", 1) for d in options.devices]
    failures = []
    if options.platform == "mac":
        failures = capture_mac(options)

    def run(name, udid):
        boot(udid)
        if options.platform == "ios":
            failures.extend(capture_ios(name, udid, options))
            return
        simctl("install", udid, options.app)
        start = {"tv": start_tv, "watch": start_watch, "vision": start_vision}[options.platform]
        failures.extend(capture_with_simctl(options.platform, name, udid, options, start))

    def guarded(name, udid):
        try:
            run(name, udid)
        except Exception as error:
            print(f"{name}: {error}", flush=True)
            failures.append(name)

    threads = [threading.Thread(target=guarded, args=d) for d in devices]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    if failures:
        sys.exit("Incomplete: " + ", ".join(failures))


if __name__ == "__main__":
    main()
