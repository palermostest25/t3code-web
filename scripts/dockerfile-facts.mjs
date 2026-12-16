#!/usr/bin/env node
// Reads the fork's Dockerfile so the native bundle stays in step with it
// without copying its lists by hand:
//   dockerfile-facts.mjs packages DOCKERFILE          OS packages the image installs
//   dockerfile-facts.mjs env DOCKERFILE KEY=VALUE...  the browser image's ENV, as
//                                                     a systemd EnvironmentFile
// The second form takes the starting environment (the Node base image's PATH
// and NODE_VERSION) and the build arguments that differ from their defaults.
import { readFileSync } from "node:fs";

const [mode, file, ...pairs] = process.argv.slice(2);
if (!["packages", "env"].includes(mode) || !file) {
  console.error("usage: dockerfile-facts.mjs packages|env DOCKERFILE [KEY=VALUE...]");
  process.exit(2);
}

// Logical instructions: continuation lines joined, comments dropped.
function instructions(text) {
  const out = [];
  let current = "";
  for (const raw of text.split("\n")) {
    const line = raw.replace(/\r$/, "");
    if (!current && /^\s*#/.test(line)) continue;
    if (current && /^\s*#/.test(line)) continue;
    if (/\\\s*$/.test(line)) { current += line.replace(/\\\s*$/, " "); continue; }
    current += line;
    if (current.trim()) out.push(current.trim());
    current = "";
  }
  if (current.trim()) out.push(current.trim());
  return out;
}

// The stages the browser target is made of, in order: base, core, browser.
const KEEP = new Set(["base", "core", "browser"]);
function stages(list) {
  const result = [];
  let name = null;
  const globalArgs = [];
  for (const ins of list) {
    const from = /^FROM\s+\S+(?:\s+AS\s+(\S+))?/i.exec(ins);
    if (from) { name = from[1] ?? null; continue; }
    if (name === null) { if (/^ARG\s/i.test(ins)) globalArgs.push(ins); continue; }
    if (KEEP.has(name)) result.push({ stage: name, ins });
  }
  return { result, globalArgs };
}

const text = readFileSync(file, "utf8");
const { result } = stages(instructions(text));

if (mode === "packages") {
  const packages = new Set();
  for (const { ins } of result) {
    for (const match of ins.matchAll(/apt-get install -y --no-install-recommends\s+([^;&|]+)/g)) {
      for (const word of match[1].trim().split(/\s+/)) {
        if (/^[a-z0-9][a-z0-9.+-]+$/.test(word)) packages.add(word);
      }
    }
  }
  // GitHub's CLI comes from GitHub's own repository; the installer adds it.
  packages.delete("gh");
  if (packages.size < 20) throw new Error(`Found only ${packages.size} packages; the Dockerfile layout changed.`);
  process.stdout.write([...packages].join("\n") + "\n");
  process.exit(0);
}

const env = new Map();
const args = new Map();
const overrides = new Map();
for (const pair of pairs) {
  const i = pair.indexOf("=");
  if (i < 1) throw new Error(`Not KEY=VALUE: ${pair}`);
  const key = pair.slice(0, i), value = pair.slice(i + 1);
  if (key === "PATH" || key === "NODE_VERSION") env.set(key, value);
  else overrides.set(key, value);
}
const expand = (value) => value.replace(/\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)/g, (_m, a, b) => {
  const key = a ?? b;
  if (env.has(key)) return env.get(key);
  if (args.has(key)) return args.get(key);
  throw new Error(`ENV refers to unknown ${key}`);
});
// ENV/ARG values: KEY=value pairs, values optionally double-quoted.
function pairsOf(body) {
  const out = [];
  const re = /([A-Za-z_][A-Za-z0-9_]*)=("(?:[^"\\]|\\.)*"|\S*)/g;
  let m;
  while ((m = re.exec(body))) {
    let value = m[2];
    if (value.startsWith('"')) value = value.slice(1, -1).replace(/\\(.)/g, "$1");
    out.push([m[1], value]);
  }
  return out;
}
for (const { ins } of result) {
  const arg = /^ARG\s+([A-Za-z_][A-Za-z0-9_]*)(?:=(.*))?$/i.exec(ins);
  if (arg) {
    const key = arg[1];
    if (overrides.has(key)) args.set(key, overrides.get(key));
    else if (arg[2] !== undefined) args.set(key, expand(arg[2].replace(/^"(.*)"$/, "$1")));
    continue;
  }
  const e = /^ENV\s+(.*)$/i.exec(ins);
  if (!e) continue;
  for (const [key, value] of pairsOf(e[1])) env.set(key, expand(value));
}
for (const key of ["PATH", "T3CODE_HOME", "T3_INFRA_BINARY", "CHROME_PATH", "T3_IMAGE_VERSION"]) {
  if (!env.has(key)) throw new Error(`The browser image sets no ${key}; the Dockerfile layout changed.`);
}
const quote = (v) => '"' + v.replace(/\\/g, "\\\\").replace(/"/g, '\\"') + '"';
process.stdout.write([...env].map(([k, v]) => `${k}=${quote(v)}`).join("\n") + "\n");
