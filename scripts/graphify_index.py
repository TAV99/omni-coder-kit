"""Offline Graphify index for this checkout, including tracked docs ignored by Git."""
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

from graphify.detect import _is_sensitive

ROOT = Path.cwd()
OUT = ROOT / "graphify-out"
SERVICE = "native/src/service.rs"
CLI = "native/src/bin/core.rs"
CLIENT = "apps/macos/OmniKit/Sources/OmniCore/IPC/RustCoreClient.swift"
# Include the index's own files even when bootstrapping from an unstaged patch.
SUPPORT = {"scripts/graphify", "scripts/graphify_index.py", "GRAPHIFY.md", "test/graphify.test.js"}


# The UI checkout keeps these two verification reports under ignored docs/.
REPORTS = {"docs/P15C-OFFLINE-REPORT.md", "docs/P15C-LIVE-REPORT.md"}


def sources():
    tracked = subprocess.check_output(["git", "ls-files", "-z"]).decode().split("\0")
    # Lead phase plans are shared with the desktop agent before their first commit.
    plans = subprocess.check_output(["git", "ls-files", "-z", "--others", "--exclude-standard",
                                     "--", ":(glob)native/plans/lead/*.md"]).decode().split("\0")
    for name in sorted(set(tracked) | set(plans) | SUPPORT | REPORTS):
        path = Path(name)
        if not name or _is_sensitive(path) or name.startswith("graphify-out/"):
            continue
        if path.is_file() and path.resolve() == ROOT / path:
            yield name, path.read_bytes()


def fingerprint(files):
    return {name: hashlib.sha256(data).hexdigest() for name, data in files.items()}


def check(files):
    try:
        saved = json.loads((OUT / "index.json").read_text())
        if (saved["inputs"] == fingerprint(files)
                and saved["sha256"] == hashlib.sha256((OUT / "graph.json").read_bytes()).hexdigest()):
            print(saved["summary"])
            return
    except (OSError, KeyError, ValueError):
        pass
    sys.exit("Missing or stale project graph. Run scripts/graphify build.")


def link_rpc(graph, files, anchors):
    """Join literal wire names across the Rust registry, clients, docs and tests."""
    registry = files.get(SERVICE, b"").decode()
    methods = {}
    for match in re.finditer(r'=>\s*"(v1\.\w+)"', registry):
        wire = match[1]
        node = "rpc_" + wire.replace(".", "_")
        methods[wire] = node
        line = "L" + str(registry.count("\n", 0, match.start()) + 1)
        graph.add_node(node, label=wire, source_file=SERVICE, source_location=line,
                       file_type="code", node_kind="rpc")
        graph.add_edge(anchors[SERVICE], node, relation="defines", confidence="EXTRACTED",
                       source_file=SERVICE, source_location=line, weight=1.0)
    if SERVICE not in files:
        # A UI-only checkout can prove a client reference, never a Core capability.
        for name, data in files.items():
            if not name.startswith("apps/") or not name.endswith(".swift"):
                continue
            text = data.decode()
            for match in re.finditer(r'"(v1\.[a-z_]\w*)"', text):
                wire = match[1]
                if wire in methods:
                    continue
                node = "rpc_" + wire.replace(".", "_")
                methods[wire] = node
                graph.add_node(node, label=wire, source_file=name, node_kind="rpc_reference",
                               source_location="L" + str(text.count("\n", 0, match.start()) + 1),
                               file_type="code")
    if not methods:
        sys.exit("No RPCs found. Check the Core registry or Swift client before rebuilding.")
    for name, data in files.items():
        if name == SERVICE or Path(name).suffix not in {".md", ".swift", ".rs", ".py", ".sh"}:
            continue
        text = data.decode()
        pattern = r'\bv1\.[a-z_]\w*\b'
        if name == CLI:
            pattern += r'|\bcall\(\s*"(\w+)"'
        elif name.startswith("native/tests/") and name.endswith(".rs"):
            pattern += r'|\bf\.(?:get|rpc|try_rpc|replay)\(\s*"(\w+)"'
        for match in re.finditer(pattern, text):
            wire = "v1." + match[1] if match.lastindex else match[0]
            if wire in methods and not graph.has_edge(anchors[name], methods[wire]):
                graph.add_edge(anchors[name], methods[wire], relation="references",
                               confidence="EXTRACTED", source_file=name, weight=1.0,
                               source_location="L" + str(text.count("\n", 0, match.start()) + 1))
    return len(methods)


def build(files):
    from graphify.analyze import god_nodes, surprising_connections
    from graphify.build import build_from_json
    from graphify.cluster import cluster, label_communities_by_hub, score_all
    from graphify.export import to_html, to_json
    from graphify.extract import _get_extractor, extract
    from graphify.report import generate

    if SERVICE not in files and (CLIENT not in files or any(n.startswith("native/src/") for n in files)):
        sys.exit("Missing Core registry. Refusing to index an incomplete checkout.")
    entry = SERVICE if SERVICE in files else CLIENT
    OUT.mkdir(exist_ok=True)
    paths = [ROOT / name for name in files if _get_extractor(ROOT / name)]
    graph = build_from_json(extract(paths, root=ROOT, cache_root=ROOT, max_workers=2),
                            root=ROOT, directed=True)
    if not graph or not any(n.get("source_file") == entry for _, n in graph.nodes(data=True)):
        sys.exit(f"Graphify did not extract {entry}. Keeping the previous index.")
    anchors = {}
    for node, attrs in graph.nodes(data=True):
        name = attrs.get("source_file")
        if name in files and Path(attrs["label"]).name == Path(name).name:
            anchors.setdefault(name, node)
    fallback = sorted(files.keys() - anchors.keys())
    for name in fallback:
        node = "file:" + name
        graph.add_node(node, label=Path(name).name, source_file=name, source_location="L1",
                       file_type="document", node_kind="file")
        anchors[name] = node
    methods = link_rpc(graph, files, anchors)
    communities = cluster(graph)
    labels = label_communities_by_hub(graph, communities)
    detection = {"total_files": len(files), "total_words": sum(len(b.split()) for b in files.values())}
    report = generate(graph, communities, score_all(graph, communities), labels,
                      god_nodes(graph), surprising_connections(graph, communities),
                      detection, {"input": 0, "output": 0}, str(ROOT))
    kind = "RPCs" if SERVICE in files else "client RPC references"
    summary = (f"{len(files)} files, {len(fallback)} fallback file nodes, {methods} {kind}, "
               f"{len(graph)} nodes, {graph.number_of_edges()} edges, {len(communities)} communities")
    with tempfile.TemporaryDirectory(dir=OUT) as scratch:
        tmp = Path(scratch)
        if not to_json(graph, communities, str(tmp / "graph.json"), community_labels=labels):
            sys.exit("Graphify declined export.")
        (tmp / "GRAPH_REPORT.md").write_text(report)
        (tmp / "index.json").write_text(json.dumps({
            "sha256": hashlib.sha256((tmp / "graph.json").read_bytes()).hexdigest(),
            "inputs": fingerprint(files), "fallback": fallback, "summary": summary
        }, indent=2))
        to_html(graph, communities, str(tmp / "graph.html"), community_labels=labels, node_limit=5000)
        if fingerprint(dict(sources())) != fingerprint(files):
            sys.exit("Source files changed during indexing. Retry scripts/graphify build.")
        for product in ("graph.html", "GRAPH_REPORT.md", "graph.json", "index.json"):
            (tmp / product).replace(OUT / product)
    print(summary)


if __name__ == "__main__":
    if OUT.is_symlink() or (OUT / "cache").is_symlink():
        sys.exit("Refusing to follow a graphify-out symlink.")
    if sys.argv[1:] == ["build"]:
        build(dict(sources()))
    elif sys.argv[1:] == ["check"]:
        check(dict(sources()))
    else:
        sys.exit("Expected build or check.")
