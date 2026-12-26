"""Between-play preference binding for the existing qualified RF replay runners.
No automatic track detection or fallback: failures stay failures, never absence.
"""
import argparse
import json
import os
import signal
from pathlib import Path
import subprocess
import sys
import time
from hps.audio_web import Settings, decoder_resampler
from hps.rf_extent import validate_samples
from hps.rf_source_owner import stream_lease, next_session


def publish(path, **state):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(path.name + ".tmp")
    temporary.write_text(json.dumps(dict(version=1, updated=time.monotonic(), **state)) + "\n")
    os.replace(temporary, path)


def command_for(source, session, seconds, bind, peer, *, samples=None, trace=False):
    if source not in ("digital", "analog") or type(session) is not int or session <= 0:
        raise ValueError("source/session")
    if samples is not None:
        if source != "digital" or seconds is not None:raise ValueError("exact sample playback is digital only")
        validate_samples(samples)
    elif type(seconds) is not int or not 1 <= seconds <= (60 if source == "analog" else 7200):
        raise ValueError("duration")
    if trace and source != "digital":raise ValueError("diagnostic trace is digital only")
    module = "hps.efm_network_run" if source == "digital" else "hps.audio_selected_analog_run"
    return [sys.executable, "-m", module, "--run", "--session", str(session),
            *( ["--samples",str(samples)] if samples is not None else ["--seconds",str(seconds)] ), "--bind", str(bind), "--peer", str(peer), "--packed-rf", *(["--trace"] if trace else [])]


def supervise(command, directory, runtime, preference, session, *, env=None):
    directory, runtime = Path(directory), Path(runtime)
    tag = ("network-" if preference == "digital" else "selected-") + str(session)
    ready, result = directory/(tag+".ready"), directory/(tag+".json")
    if ready.exists() or result.exists():
        raise ValueError("A fresh session is required")
    state = dict(source=preference, preference=preference, session=session)
    if preference == "digital" and env:
        state["resampler"] = env.get("ENDGAME_DIGITAL_RESAMPLER", "best")
    if preference == "analog" and env:
        state["analog_resampler"] = env.get("ENDGAME_ANALOG_RESAMPLER", "best")
    child = None
    try:
        with (directory/(tag+".owner.log")).open("x") as log:
            publish(runtime, **state, phase="starting", message="Waiting for the RF sender; decoder startup pending.")
            child = subprocess.Popen(command, cwd=directory, env=env, stdout=log, stderr=subprocess.STDOUT, start_new_session=(os.name == "posix"))
            while child.poll() is None:
                started = ready.exists()
                publish(runtime, **state, phase="running" if started else "starting",
                        message="Decoder endpoint ready; playback follows the RF stream." if started else "Starting decoder.")
                time.sleep(.25)
            data = json.loads(result.read_text()) if result.exists() else {}
            if child.returncode or data.get("status") != "PASS" or data.get("session") != session:
                raise RuntimeError("Playback failed; see " + str(directory/(tag+".owner.log")))
        publish(runtime, **state, phase="idle", message="Playback completed. Audio is stopped.")
        return data
    except BaseException:
        if child is not None and child.poll() is None:
            if os.name == "posix": os.killpg(child.pid, signal.SIGINT)
            else: child.terminate()
            try:
                child.wait(timeout=12)
            except subprocess.TimeoutExpired:
                if os.name == "posix": os.killpg(child.pid, signal.SIGKILL)
                else: child.kill()
                child.wait()
        publish(runtime, **state, phase="error", message="Playback failed or was interrupted. No automatic audio track fallback was attempted.")
        raise


def main():
    import ipaddress
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--settings", type=Path, required=True)
    parser.add_argument("--runtime", type=Path, required=True)
    sessions = parser.add_mutually_exclusive_group(required=True)
    sessions.add_argument("--session", type=int)
    sessions.add_argument("--auto-session", action="store_true", help="Allocate after ADC has released the endpoint")
    extent=parser.add_mutually_exclusive_group(required=True)
    extent.add_argument("--seconds", type=int)
    extent.add_argument("--samples", type=int)
    parser.add_argument("--trace", action="store_true")
    parser.add_argument("--bind", type=ipaddress.IPv4Address, required=True)
    parser.add_argument("--peer", type=ipaddress.IPv4Address, required=True)
    parser.add_argument("--digital-dir", type=Path, default=Path("/run/endgame-efm"))
    parser.add_argument("--analog-dir", type=Path, default=Path("/run/endgame-analog"))
    recovery = parser.add_mutually_exclusive_group()
    recovery.add_argument("--recover-full", action="store_true")
    recovery.add_argument("--recover-source", action="store_true")
    args = parser.parse_args()
    os.sched_setaffinity(0, {0})
    args.runtime.parent.mkdir(parents=True, exist_ok=True)
    # One playback owner; web changes do not mutate this captured preference.
    with stream_lease(args.runtime):
        if args.auto_session:
            args.session = next_session(args.runtime)
        saved = Settings(args.settings)
        preference = "digital" if saved.preference == "auto" else saved.preference
        command = command_for(preference, args.session, args.seconds, args.bind, args.peer, samples=args.samples, trace=args.trace)
        if args.recover_full or args.recover_source:
            if preference != "analog": raise ValueError("Guarded recovery is analog only")
            command.append("--recover-full" if args.recover_full else "--recover-source")
        environment = dict(os.environ)
        environment['ENDGAME_RF_MODE'] = 'stream'
        # Preserve the most recently tested analog timing (explicit prefill15).
        if preference == "analog":
            environment.setdefault("ENDGAME_ANALOG_PREFILL_PACKETS", "15")
        with decoder_resampler(saved, preference, args.runtime) as mode:
            environment['ENDGAME_DIGITAL_RESAMPLER' if preference == 'digital' else 'ENDGAME_ANALOG_RESAMPLER'] = mode
            data = supervise(command, args.digital_dir if preference == "digital" else args.analog_dir,
                             args.runtime, preference, args.session, env=environment)
        print(json.dumps(data), flush=True)

if __name__ == "__main__":
    main()
