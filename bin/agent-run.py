#!/usr/bin/env python3
"""带超时的命令执行器（macOS 没有 GNU timeout）。

用法：
  agent-run.py <timeout_sec> <workdir> <stdout_file> <stderr_file> -- <cmd...>

超时后先 SIGTERM 整个进程组，5 秒不退再 SIGKILL。
退出码：命令原退出码；超时返回 124。
"""

import os
import signal
import subprocess
import sys


def main() -> int:
    timeout = int(sys.argv[1])
    workdir = sys.argv[2]
    out_path = sys.argv[3]
    err_path = sys.argv[4]
    sep = sys.argv.index("--")
    cmd = sys.argv[sep + 1:]
    if not cmd:
        print("missing command", file=sys.stderr)
        return 2

    with open(out_path, "wb") as out, open(err_path, "wb") as err:
        proc = subprocess.Popen(
            cmd, cwd=workdir, stdout=out, stderr=err, start_new_session=True
        )
        try:
            return proc.wait(timeout=timeout if timeout > 0 else None)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
                proc.wait(timeout=5)
            except Exception:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except Exception:
                    pass
                proc.wait()
            with open(err_path, "ab") as err:
                err.write(f"\n[agent-run] timeout after {timeout}s\n".encode())
            return 124


if __name__ == "__main__":
    sys.exit(main())
