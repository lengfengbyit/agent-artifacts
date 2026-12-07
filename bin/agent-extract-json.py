#!/usr/bin/env python3
"""从 agent 输出里提取一个 JSON 对象。

支持两种输入：
  1. OpenCode 的 JSONL（每行一个事件，取 type=text 的 part.text）
  2. Trae / CodeBuddy 的纯文本（直接在全文里找）

策略：先收集所有能被 json.JSONDecoder 解析的对象，优先取带 verdict 的最后一个。
用法：agent-extract-json.py <input> <output>
"""

import json
import sys


def text_parts(raw: str) -> str:
    texts = []
    for line in raw.splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            event = json.loads(line)
        except Exception:
            continue
        if event.get("type") == "text":
            part = event.get("part") or {}
            if part.get("text"):
                texts.append(part["text"])
    return "\n".join(texts).strip()


def find_objects(s: str):
    decoder = json.JSONDecoder()
    out = []
    i = 0
    while i < len(s):
        j = s.find("{", i)
        if j < 0:
            break
        try:
            obj, end = decoder.raw_decode(s[j:])
            out.append(obj)
            i = j + end
        except Exception:
            i = j + 1
    return out


def main() -> int:
    raw = open(sys.argv[1], encoding="utf-8", errors="ignore").read()
    text = text_parts(raw)
    candidates = find_objects(text) if text else []
    if not candidates:
        candidates = find_objects(raw)
    if not candidates:
        print("could not parse JSON", file=sys.stderr)
        return 3

    with_verdict = [o for o in candidates if isinstance(o, dict) and "verdict" in o]
    obj = with_verdict[-1] if with_verdict else candidates[-1]
    json.dump(obj, open(sys.argv[2], "w"), ensure_ascii=False, indent=2)
    return 0


if __name__ == "__main__":
    sys.exit(main())
