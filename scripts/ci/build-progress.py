"""Report observed Xcode tasks without streaming compiler commands or private paths."""
import os
from collections import Counter
from pathlib import Path
import re
import subprocess
import sys
import time

PHASES = {
    'Resolve': 'Resolving packages', 'Fetching': 'Fetching packages',
    'Creating': 'Preparing packages', 'Checking': 'Checking out packages',
    'ComputeTargetDependencyGraph': 'Computing dependencies',
    'CreateBuildDescription': 'Preparing build', 'ProcessXCFramework': 'Preparing frameworks',
    'CompileC': 'Compiling C / Objective-C', 'CompileSwift': 'Compiling Swift',
    'SwiftCompile': 'Compiling Swift', 'SwiftDriver': 'Compiling Swift',
    'SwiftEmitModule': 'Emitting Swift module', 'CompileStoryboard': 'Compiling storyboards',
    'CompileAssetCatalogVariant': 'Compiling assets', 'Ld': 'Linking',
    'GenerateDSYMFile': 'Generating crash symbols', 'PhaseScriptExecution': 'Running build script',
    'ProcessInfoPlistFile': 'Processing Info.plist', 'Validate': 'Validating app',
}
TARGET = re.compile(r"\(in target '([A-Za-z0-9._ +\-]{1,80})' from project ")
TIMING = re.compile(r"([\w .+/-]+) \((\d+) tasks?\)\s*\|\s*([\d.]+) seconds?")


def build_summary(log):
    """Count Xcode's task results, not GitHub downloads or timestamp matches."""
    results = Counter()
    timings = []
    with log.open(errors='replace') as stream:
        for line in stream:
            line = line.strip()
            if line in ('Cache hit', 'Cache miss'):
                results[line] += 1
            elif match := TIMING.fullmatch(line):
                timings.append((float(match[3]), match[1], match[2]))
    hits, misses = results['Cache hit'], results['Cache miss']
    yield '### Xcode build'
    if hits + misses:
        yield f'Cache outcomes reported by Xcode: {hits} hits, {misses} misses ({hits / (hits + misses):.1%} hit rate).'
    else:
        yield 'Xcode did not report individual cache outcomes.'
    if timings:
        yield '\nTask totals include parallel work and can exceed wall time.\n'
        yield '| Task | Count | Seconds |'
        yield '| --- | ---: | ---: |'
        for seconds, task, count in sorted(timings, reverse=True):
            yield f'| {task} | {count} | {seconds:.2f} |'


def report(command, directory, poll=5, heartbeat=30):
    log = directory / 'personal-build.log'
    packaging = directory / 'packaging.log'
    offset = 0
    start = last_report = last_output = time.monotonic()
    phase = reported = 'Preparing build tools'
    print(f'[00:00] {phase}', flush=True)
    process = subprocess.Popen(command)
    while process.poll() is None:
        try:
            process.wait(timeout=poll)
        except subprocess.TimeoutExpired:
            pass
        now = time.monotonic()
        if log.exists():
            if log.stat().st_size < offset:  # package resolution retry
                offset = 0
            if not offset:
                phase = 'Starting Xcode'
            with log.open('rb') as stream:
                stream.seek(offset)
                for line in stream:
                    task = line.split(b' ', 1)[0].decode(errors='replace').strip()
                    if task in PHASES:
                        match = TARGET.search(line.decode(errors='replace'))
                        phase = PHASES[task] + (f' · {match[1]}' if match else '')
                    elif line.startswith(b'** BUILD SUCCEEDED **'):
                        phase = 'Checking symbols and staging the app'
                if stream.tell() != offset:
                    last_output = now
                    offset = stream.tell()
        if packaging.exists():
            phase = 'Signing and packaging the IPA'
        if phase != reported or now - last_report >= heartbeat or process.returncode is not None:
            minutes, seconds = divmod(int(now - start), 60)
            quiet = int(now - last_output)
            detail = f'Last Xcode output {quiet}s ago' if quiet >= heartbeat else f'Xcode log {offset:,} bytes'
            print(f'[{minutes:02d}:{seconds:02d}] {phase} · {detail}', flush=True)
            reported, last_report = phase, now
    if process.returncode == 0 and log.exists():
        summary = '\n'.join(build_summary(log))
        print(summary, flush=True)
        if path := os.environ.get('GITHUB_STEP_SUMMARY'):
            with open(path, 'a') as stream:
                print(summary, file=stream)
    return process.returncode


if __name__ == '__main__':
    sys.exit(report(['bash', 'scripts/ci/personal-build.sh', sys.argv[1]], Path(os.environ['RUNNER_TEMP'])))
