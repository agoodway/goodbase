"""Run a scenario in its own process group and fail if workers outlive it."""

import os
import signal
import subprocess
import sys
import time


def signal_group(group, sig):
    try:
        os.killpg(group, sig)
        return True
    except ProcessLookupError:
        return False


def main(args):
    child = subprocess.Popen(args, start_new_session=True)
    try:
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
        status = child.wait()
        for _ in range(20):
            if not signal_group(child.pid, 0):
                return status
            time.sleep(0.05)
        print("Scenario left running workers", file=sys.stderr)
        return 1
    finally:
        if signal_group(child.pid, signal.SIGTERM):
            time.sleep(0.2)
            signal_group(child.pid, signal.SIGKILL)
        child.wait()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
