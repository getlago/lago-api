#!/usr/bin/env python3
"""Render weighted samples from a processed Vernier profile as a static SVG."""

import argparse
import html
import json
import re
import sys
from dataclasses import dataclass, field
from pathlib import Path
from xml.etree import ElementTree


@dataclass
class Node:
    label: str
    location: str
    weight: float = 0
    children: dict = field(default_factory=dict)


def aligned(table, key, index, default=None):
    values = table.get(key, [])
    return values[index] if index < len(values) else default


def public_path(filename):
    normalized = filename.replace("\\", "/")
    match = re.search(r"/(?:app|spec|lib|config|vendor)/", normalized)
    if match:
        return normalized[match.end():] if match.group(0).startswith("/vendor/") else normalized[match.start() + 1:]
    if normalized.startswith("/"):
        return "<absolute path>"
    return normalized


APP_DIRS = {"models", "services", "jobs", "controllers", "queries", "serializers", "graphql",
            "mutations", "resolvers", "types", "policies", "concerns", "mailers", "helpers",
            "channels", "validators", "uploaders", "presenters"}


def is_application_frame(filename):
    normalized = filename.replace("\\", "/")
    match = re.search(r"(?:^|/)app/([^/]+)(?:/|$)", normalized)
    return bool(match and match.group(1) in APP_DIRS)


def build(profile, application_only=False):
    threads = profile.get("threads", [])
    thread = next((t for t in threads if t.get("isMainThread")), None)
    if thread is None:
        raise ValueError("profile has no main thread")
    funcs, frames = thread["funcTable"], thread["frameTable"]
    strings = thread["stringArray"]
    stacks = thread["stackTable"]
    root = Node("root", "")
    skipped = 0
    samples = thread.get("samples", {})
    for i, stack in enumerate(samples.get("stack", [])):
        if stack is None:
            skipped += 1
            continue
        weight = aligned(samples, "weight", i, 1)
        if not isinstance(weight, (int, float)) or weight < 0:
            raise ValueError(f"invalid sample weight at index {i}")
        chain = []
        seen = set()
        while stack is not None:
            if stack in seen:
                raise ValueError("cycle in stackTable.prefix")
            seen.add(stack)
            frame = aligned(stacks, "frame", stack)
            func = aligned(frames, "func", frame)
            if func is None:
                raise ValueError(f"invalid frame reference at sample {i}")
            name_idx = aligned(funcs, "name", func)
            file_idx = aligned(funcs, "fileName", func)
            name = strings[name_idx] if name_idx is not None and name_idx < len(strings) else "<unknown>"
            filename = strings[file_idx] if file_idx is not None and file_idx < len(strings) else "<unknown>"
            filename = public_path(filename)
            line = aligned(frames, "line", frame)
            location = f"{filename}:{line}" if line is not None else filename
            identity = (name, filename, line)
            chain.append((identity, name, location))
            stack = aligned(stacks, "prefix", stack)
        if application_only:
            chain = [entry for entry in chain if is_application_frame(entry[2].split(":", 1)[0])]
            if not chain:
                chain = [(("[outside application]", "<outside application>", None),
                          "[outside application]", "framework/native frames folded")]
        node = root
        root.weight += weight
        for identity, name, location in reversed(chain):
            node = node.children.setdefault(identity, Node(name, location))
            node.weight += weight
    return root, skipped, len(samples.get("stack", []))


def render(root, skipped, count, title, application_only=False):
    width, row, pad, left = 1200, 24, 4, 12
    levels = 0
    todo = [(root, 0)]
    while todo:
        node, depth = todo.pop()
        levels = max(levels, depth)
        todo.extend((child, depth + 1) for child in node.children.values())
    height = max(120, (levels + 1) * row + 94 + (18 if application_only else 0))
    total = root.weight or 1
    out = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" viewBox="0 0 {width} {height}">',
           '<style>text{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;fill:#18232b}.title{font-size:18px;font-weight:700}.meta{font-size:12px}.frame{stroke:#fff;stroke-width:1}.label{font-size:11px}</style>',
           '<rect width="100%" height="100%" fill="#fbfaf6"/>',
           f'<text class="title" x="{left}" y="25">{html.escape(title)}</text>',
           f'<text class="meta" x="{left}" y="45">Main thread · {count} samples · weight total {root.weight:g} · skipped null stacks {skipped}</text>']
    if application_only:
        out.append(f'<text class="meta" x="{left}" y="61">Application frames only; framework/native frames folded; weights include their time.</text>')

    def draw(node, x, depth, span):
        children = sorted(node.children.values(), key=lambda n: (-n.weight, n.label, n.location))
        cursor = x
        for child in children:
            cw = span * child.weight / node.weight if node.weight else 0
            y = (78 if application_only else 60) + (levels - depth - 1) * row
            tip = html.escape(f"{child.label} — {child.location}; weight {child.weight:g} ({100 * child.weight / total:.2f}%)", quote=True)
            out.append(f'<g><title>{tip}</title><rect class="frame" x="{cursor:.3f}" y="{y}" width="{cw:.3f}" height="{row-pad}" rx="2" fill="#b9d8d2"/>')
            if cw >= 18:
                # At 11px monospace, roughly 6.6px per glyph; reserve horizontal padding.
                chars = max(0, int((cw - 8) / 6.6))
                label = child.label if len(child.label) <= chars else (child.label[:max(0, chars - 1)] + "…")
                if label:
                    out.append(f'<text class="label" x="{cursor+4:.3f}" y="{y+15}">{html.escape(label)}</text>')
            out.append('</g>')
            if child.children:
                draw(child, cursor, depth + 1, cw)
            cursor += cw

    draw(root, left, 0, width - 2 * left)
    footer_y = height - (28 if application_only else 14)
    if application_only:
        out.append(f'<text class="meta" x="{left}" y="{footer_y}">Frames below 0.3px are retained without labels. Sampled wall time (includes waits); widths normalized per profile;</text>')
        out.append(f'<text class="meta" x="{left}" y="{footer_y + 14}">compare elapsed metrics separately.</text></svg>')
    else:
        out.append(f'<text class="meta" x="{left}" y="{footer_y}">Frames below 0.3px are retained without labels. Sampled wall time (includes waits); widths normalized per profile; compare elapsed metrics separately.</text></svg>')
    return "\n".join(out)


def self_test():
    profile = {"threads": [{"isMainThread": True,
        "funcTable": {"name": [0, 1, 2], "fileName": [3, 3, 4]},
        "frameTable": {"func": [0, 1, 2], "line": [1, 2, 3]},
        "stringArray": ["root", "recurse", "</script><script>leak</script>", "/Users/private/app/services/demo.rb", "/home/private/secret.rb"],
        "stackTable": {"frame": [0, 1, 2, 1], "prefix": [None, 0, 1, 1]},
        "samples": {"stack": [2, 3, None], "weight": [7, 3, 99]}}]}
    root, skipped, count = build(profile)
    assert root.weight == 10 and skipped == 1 and count == 3
    root_node = next(iter(root.children.values()))
    assert root_node.weight == 10
    recurse_node = next(iter(root_node.children.values()))
    assert sorted(child.weight for child in recurse_node.children.values()) == [3, 7]
    svg = render(root, skipped, count, "<safe>")
    parsed = ElementTree.fromstring(svg)
    ns = {"s": "http://www.w3.org/2000/svg"}
    rects = [r for r in parsed.findall(".//s:rect", ns) if r.get("class") == "frame"]
    root_rect = max(rects, key=lambda e: float(e.attrib["width"]))
    deepest_y = max(float(r.attrib["y"]) for r in rects if "y" in r.attrib)
    assert float(root_rect.attrib["y"]) > deepest_y - 1
    labels = parsed.findall(".//s:text[@class='label']", ns)
    frames_by_x = {round(float(r.attrib["x"]), 3): float(r.attrib["width"]) for r in rects}
    assert all(len(label.text or "") * 6.6 <= frames_by_x[round(float(label.attrib["x"]) - 4, 3)] - 8 for label in labels)
    assert "<script>" not in svg and "&lt;script&gt;" in svg
    assert "private" not in svg and "services/demo.rb:1" in svg
    filtered_profile = {"threads": [{"isMainThread": True,
        "funcTable": {"name": [0, 1, 2, 3], "fileName": [4, 5, 6, 7]},
        "frameTable": {"func": [0, 1, 2, 3], "line": [1, 2, 3, 4]},
        "stringArray": ["app_method", "framework", "native", "other", "app/services/a.rb", "lib/framework.rb", "<cfunc>", "other.rb"],
        "stackTable": {"frame": [0, 1, 2, 3], "prefix": [None, 0, 1, None]},
        "samples": {"stack": [2, 3], "weight": [7, 3]}}]}
    full_root, _, _ = build(filtered_profile)
    app_root, _, _ = build(filtered_profile, application_only=True)
    assert full_root.weight == app_root.weight == 10
    app_method = next(child for child in app_root.children.values() if child.label == "app_method")
    assert app_method.weight == 7
    assert any(child.label == "[outside application]" for child in app_root.children.values())
    assert "Application frames only; framework/native frames folded; weights include their time." in render(
        app_root, 0, 2, "test", application_only=True)
    print("Self-test passed: weights 10/7/3, recursion, null stacks, escaped text, sanitized paths, XML, bottom-root geometry.")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", type=Path, nargs="?")
    parser.add_argument("output", type=Path, nargs="?")
    parser.add_argument("--title", default="Vernier weighted sample flamegraph")
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--application-only", action="store_true",
                        help="fold non-application stack frames while preserving their sample weights")
    args = parser.parse_args()
    if args.self_test:
        return self_test()
    if not args.input or not args.output:
        parser.error("input and output are required unless --self-test is used")
    try:
        profile = json.loads(args.input.read_text())
        root, skipped, count = build(profile, application_only=args.application_only)
        args.output.write_text(render(root, skipped, count, args.title, application_only=args.application_only))
        print(f"Rendered {count} main-thread samples (weight {root.weight:g}); skipped {skipped} null stacks.")
    except (OSError, ValueError, KeyError, json.JSONDecodeError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
