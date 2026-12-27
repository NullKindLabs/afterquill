import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";

const read = (path) => readFileSync(new URL(path, import.meta.url), "utf8");
const constants = [
  ...read("../crates/hewn-runtime/src/speech_helper.rs").matchAll(
    /^(?:#\[cfg\((.+)\)\]\n)?pub const HELPER_BIN: &str = "(.+)";$/gm,
  ),
];

// With another name, the app finds no helper and uses the slow whisper-cli without an error.
for (const [os, script, commands, installed] of [
  ["macos", "bundle-workers.sh", ["cp", "chmod", "codesign"], (name) => `"$OUT/${name}"`],
  ["linux", "bundle-workers-linux.sh", ["cp", "chmod"], (name) => `"$OUT/${name}"`],
  ["windows", "bundle-workers-windows.ps1", ["Copy-Item"], (name) => `(Join-Path $Out "${name}.exe")`],
]) {
  test(`${script} installs the helper with the name that the app starts on ${os}`, () => {
    const names = constants
      .filter(([, cfg]) => !cfg || cfg.includes(`"${os}"`) !== cfg.startsWith("not("))
      .map(([, , name]) => name);
    assert.equal(names.length, 1, `one HELPER_BIN for ${os}`);
    const lines = read(script).split("\n");
    for (const command of commands) {
      assert.ok(
        lines.some((line) => line.startsWith(`${command} `) && line.includes(installed(names[0]))),
        `${script}: no ${command} for ${names[0]}`,
      );
    }
  });
}
