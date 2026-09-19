"""Insert `##` doc lines above public functions that lack them. Usage from other scripts:
   from docfn import doc; doc(path, {"func_name(": "doc text (may contain \\n)"} )"""
import re
def doc(path, table):
    lines = open(path).read().split("\n")
    out = []
    i = 0
    used = set()
    while i < len(lines):
        line = lines[i]
        m = re.match(r"^(static )?func ([a-z_0-9]+)\(", line)
        key = None
        if m:
            for k in table:
                if line.startswith(k) or line.startswith("static " + k):
                    key = k
        if key and (not out or not out[-1].startswith("##")):
            for d in table[key].split("\n"):
                out.append("## " + d)
            used.add(key)
        out.append(line)
        i += 1
    missing = [k for k in table if k not in used and not any(l.startswith(k) or l.startswith("static " + k) for l in lines)]
    if missing:
        raise SystemExit(f"{path}: no such function(s) {missing}")
    open(path, "w").write("\n".join(out))
