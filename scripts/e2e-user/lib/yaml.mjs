// Minimal YAML reader for the scenario files (no dependency). Supports the subset the scenarios
// use: block mappings, block sequences ("- "), flow mappings ({ a: 1, b: "x" }), flow sequences
// ([a, b]), quoted and plain scalars, numbers, booleans, null, "#" comments and "|" block text.
// Anything else is an error, with the line number.

export function parseYaml(text, file = "<yaml>") {
  const lines = text.split("\n").map((raw, i) => ({ raw, n: i + 1 }));
  const rows = [];
  for (let i = 0; i < lines.length; i++) {
    const { raw, n } = lines[i];
    const body = stripComment(raw);
    if (!body.trim()) continue;
    rows.push({ indent: body.length - body.trimStart().length, text: body.trim(), n, i });
  }
  let pos = 0;

  const fail = (row, msg) => { throw new Error(`${file}:${row?.n ?? "?"}: ${msg}`); };

  function block(indent) {
    const row = rows[pos];
    if (!row || row.indent < indent) return null;
    return row.text.startsWith("- ") || row.text === "-" ? seq(row.indent) : map(row.indent);
  }

  function seq(indent) {
    const out = [];
    while (pos < rows.length && rows[pos].indent === indent && (rows[pos].text.startsWith("- ") || rows[pos].text === "-")) {
      const row = rows[pos];
      const rest = row.text === "-" ? "" : row.text.slice(2).trim();
      if (!rest) { pos++; out.push(block(indent + 1)); continue; }
      if (rest.startsWith("{") || rest.startsWith("[") || rest.startsWith('"') || rest.startsWith("'") || !keyMatch(rest)) {
        pos++; out.push(scalar(rest, row)); continue;
      }
      // "- key: value" opens a mapping whose other keys sit at indent + 2.
      const childIndent = indent + 2;
      rows[pos] = { ...row, indent: childIndent, text: rest };
      out.push(map(childIndent));
    }
    return out;
  }

  function map(indent) {
    const out = {};
    while (pos < rows.length && rows[pos].indent === indent && !rows[pos].text.startsWith("- ")) {
      const row = rows[pos];
      const m = keyMatch(row.text);
      if (!m) fail(row, `expected "key: value", got "${row.text}"`);
      const [, key, rest] = m;
      pos++;
      if (rest === "|" || rest === "|-") {
        const parts = [];
        const start = row.i + 1;
        let j = start;
        let base = null;
        for (; j < lines.length; j++) {
          const l = lines[j].raw;
          if (!l.trim()) { parts.push(""); continue; }
          const ind = l.length - l.trimStart().length;
          if (ind <= indent) break;
          base ??= ind;
          parts.push(l.slice(base));
        }
        while (parts.length && parts[parts.length - 1] === "") parts.pop();
        out[key] = parts.join("\n") + (rest === "|" ? "\n" : "");
        while (pos < rows.length && rows[pos].i < j) pos++;
      } else if (rest === "") {
        const next = rows[pos];
        out[key] = next && next.indent > indent ? block(next.indent) : next && next.indent === indent && next.text.startsWith("- ") ? seq(indent) : null;
      } else {
        out[key] = scalar(rest, row);
      }
    }
    return out;
  }

  const result = block(0);
  if (pos < rows.length) fail(rows[pos], `unexpected indentation`);
  return result;

  function scalar(s, row) {
    if (!/^["'{[]/.test(s)) return plain(s);
    const p = { s, i: 0 };
    const v = flow(p, row);
    skipWs(p);
    if (p.i < s.length) fail(row, `trailing text "${s.slice(p.i)}"`);
    return v;
  }
  function flow(p, row) {
    skipWs(p);
    const c = p.s[p.i];
    if (c === "{") {
      p.i++;
      const o = {};
      for (;;) {
        skipWs(p);
        if (p.s[p.i] === "}") { p.i++; return o; }
        const key = flowToken(p, ":", row);
        if (p.s[p.i] !== ":") fail(row, `expected ":" in flow mapping`);
        p.i++;
        o[key] = flow(p, row);
        skipWs(p);
        if (p.s[p.i] === ",") { p.i++; continue; }
        if (p.s[p.i] === "}") { p.i++; return o; }
        fail(row, `expected "," or "}" in flow mapping`);
      }
    }
    if (c === "[") {
      p.i++;
      const a = [];
      for (;;) {
        skipWs(p);
        if (p.s[p.i] === "]") { p.i++; return a; }
        a.push(flow(p, row));
        skipWs(p);
        if (p.s[p.i] === ",") { p.i++; continue; }
        if (p.s[p.i] === "]") { p.i++; return a; }
        fail(row, `expected "," or "]" in flow sequence`);
      }
    }
    if (c === '"' || c === "'") return quoted(p, row);
    return plain(flowToken(p, ",}]", row));
  }
  function flowToken(p, stops, row) {
    skipWs(p);
    if (p.s[p.i] === '"' || p.s[p.i] === "'") return quoted(p, row);
    let out = "";
    while (p.i < p.s.length) {
      const ch = p.s[p.i];
      if (stops.includes(ch) && (ch !== ":" || p.s[p.i + 1] === " " || p.i + 1 === p.s.length)) break;
      if ((ch === "," || ch === "}" || ch === "]") && stops !== ":") break;
      out += ch;
      p.i++;
    }
    return out.trim();
  }
  function quoted(p, row) {
    const q = p.s[p.i++];
    let out = "";
    while (p.i < p.s.length && p.s[p.i] !== q) {
      if (q === '"' && p.s[p.i] === "\\") {
        const e = p.s[++p.i];
        out += e === "n" ? "\n" : e === "t" ? "\t" : e;
        p.i++;
        continue;
      }
      if (q === "'" && p.s[p.i] === "'" && p.s[p.i + 1] === "'") { out += "'"; p.i += 2; continue; }
      out += p.s[p.i++];
    }
    if (p.s[p.i] !== q) fail(row, "unterminated string");
    p.i++;
    return out;
  }
}

function skipWs(p) { while (p.s[p.i] === " " || p.s[p.i] === "\t") p.i++; }

function keyMatch(text) {
  const m = text.match(/^("[^"]*"|'[^']*'|[^:{}[\],]+?):(?:\s+(.*))?$/);
  if (!m) return null;
  const key = m[1].replace(/^["']|["']$/g, "").trim();
  return [m[0], key, (m[2] ?? "").trim()];
}

function plain(s) {
  if (s === "" || s === "~" || s === "null") return null;
  if (s === "true") return true;
  if (s === "false") return false;
  if (/^-?\d+(\.\d+)?$/.test(s)) return Number(s);
  return s;
}

function stripComment(line) {
  let q = null;
  for (let i = 0; i < line.length; i++) {
    const c = line[i];
    if (q) { if (c === q) q = null; continue; }
    if ((c === '"' || c === "'") && (i === 0 || " :[{,".includes(line[i - 1]))) q = c;
    else if (c === "#" && (i === 0 || line[i - 1] === " ")) return line.slice(0, i).trimEnd();
  }
  return line.trimEnd();
}
