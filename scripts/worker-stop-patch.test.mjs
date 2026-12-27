import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";

test("whisper.cpp gets its encoder stop before anything else in the helper build can copy it", () => {
  const cmake = readFileSync(new URL("worker-helper/CMakeLists.txt", import.meta.url), "utf8");
  const patched = cmake.indexOf('file(WRITE "${WHISPER_CPP}"');
  const target = cmake.indexOf("set(TARGET hewn-whisper-helper)");
  assert.ok(patched !== -1 && target !== -1 && patched < target);
});
