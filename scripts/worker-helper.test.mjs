import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("../", import.meta.url));
const read = (path) => readFileSync(join(root, path), "utf8");

// Keep pinned to the whisper.cpp revision audited for ALLOWED_NO_STATE_CALLS.
const WHISPER_COMMIT = "96ec4d9823e9d0211944172da35f9f29134af990";

// APIs verified against pinned whisper.cpp v1.9.6 not to require ctx->state.
const ALLOWED_NO_STATE_CALLS = new Set([
  "whisper_log_set",
  "whisper_context_default_params",
  "whisper_init_from_file_with_params_no_state",
  "whisper_init_state",
  "whisper_free_state",
  "whisper_free",
  "whisper_lang_id",
  "whisper_lang_str",
  "whisper_n_text_ctx",
  "whisper_token_eot",
  "whisper_full_default_params",
  "whisper_full_with_state",
  "whisper_full_n_segments_from_state",
  "whisper_full_get_segment_text_from_state",
  "whisper_full_n_tokens_from_state",
  "whisper_full_get_token_id_from_state",
  "whisper_full_lang_id_from_state",
]);

function stripCppCommentsAndStrings(source) {
  let out = "";
  for (let i = 0; i < source.length; i += 1) {
    const ch = source[i];
    const next = source[i + 1];
    if (ch === "/" && next === "/") {
      i += 2;
      while (i < source.length && source[i] !== "\n") i += 1;
      out += "\n";
      continue;
    }
    if (ch === "/" && next === "*") {
      i += 2;
      while (i < source.length && !(source[i] === "*" && source[i + 1] === "/")) i += 1;
      i += 1;
      out += " ";
      continue;
    }
    if (ch === '"' || ch === "'") {
      const quote = ch;
      i += 1;
      while (i < source.length) {
        if (source[i] === "\\") {
          i += 2;
          continue;
        }
        if (source[i] === quote) break;
        i += 1;
      }
      out += " ";
      continue;
    }
    out += ch;
  }
  return out;
}

function collectWhisperCalls(source) {
  const code = stripCppCommentsAndStrings(source);
  return [...code.matchAll(/\b(whisper_[A-Za-z0-9_]*)\s*\(/g)].map((m) => m[1]);
}

function findDisallowedCalls(source) {
  return collectWhisperCalls(source).filter((name) => !ALLOWED_NO_STATE_CALLS.has(name));
}

function extractFunctionBody(source, name) {
  const pattern = new RegExp(`^[^\\n;]*\\b${name}\\s*\\([^;{]*\\)\\s*\\{`, "m");
  const match = pattern.exec(source);
  assert.ok(match, `Missing definition for ${name}`);
  let depth = 1;
  let i = match.index + match[0].length;
  while (i < source.length && depth > 0) {
    if (source[i] === "{") depth += 1;
    else if (source[i] === "}") depth -= 1;
    i += 1;
  }
  assert.equal(depth, 0, `Unclosed brace while reading ${name}`);
  return source.slice(match.index, i);
}

test("hewn-whisper-helper initializes without default state and uses only state-safe APIs", () => {
  const helper = read("scripts/worker-helper/hewn-whisper-helper.cpp");
  const calls = collectWhisperCalls(helper);
  const count = (name) => calls.filter((c) => c === name).length;

  assert.equal(count("whisper_init_from_file_with_params_no_state"), 1);
  assert.equal(count("whisper_init_state"), 1);
  assert.equal(count("whisper_free_state"), 1);
  assert.equal(count("whisper_full_with_state"), 1);
  assert.deepEqual(findDisallowedCalls(helper), []);

  const bundle = read("scripts/bundle-workers.sh");
  const pinned = bundle.match(/^WHISPER_COMMIT="([^"]+)"/m)?.[1];
  assert.equal(pinned, WHISPER_COMMIT, "Recheck ALLOWED_NO_STATE_CALLS after bumping whisper.cpp");
});

test("call checker ignores comments and strings and rejects default-state APIs", () => {
  const cleanSample = `
    // whisper_init_from_file_with_params(path, params);
    /* whisper_full(ctx, params, data, n); */
    const char * msg = "whisper_decode(ctx, tokens, n, 0, 1)";
    ctx = whisper_init_from_file_with_params_no_state(path, params);
  `;
  assert.deepEqual(findDisallowedCalls(cleanSample), []);

  const badSample = `
    ctx = whisper_init_from_file_with_params(path, params);
    whisper_full(ctx, params, data, n);
    int segs = whisper_full_n_segments(ctx);
  `;
  assert.deepEqual(findDisallowedCalls(badSample), [
    "whisper_init_from_file_with_params",
    "whisper_full",
    "whisper_full_n_segments",
  ]);
});

test("cached whisper.cpp keeps allowed helper APIs free of ctx->state reads", (t) => {
  const build = process.env.HEWN_WORKER_BUILD_DIR || join(root, "target/worker-build");
  const path = join(build, "src/whisper/src/whisper.cpp");
  if (!existsSync(path)) return t.skip("Worker sources absent, using pinned audit only");

  const source = stripCppCommentsAndStrings(readFileSync(path, "utf8"));
  for (const name of ALLOWED_NO_STATE_CALLS) {
    const body = extractFunctionBody(source, name);
    if (name === "whisper_free") {
      assert.match(body, /whisper_free_state\(ctx->state\)/);
      const otherStateRefs = body.replaceAll("whisper_free_state(ctx->state)", "");
      assert.doesNotMatch(otherStateRefs, /\bctx->state\b/);
    } else if (name === "whisper_free_state") {
      assert.match(body, /if\s*\(\s*state\s*\)/);
      assert.doesNotMatch(body, /\bctx->state\b/);
    } else {
      assert.doesNotMatch(body, /\bctx->state\b/, `${name} must not read ctx->state`);
    }
  }
  const rawSource = readFileSync(path, "utf8");
  const defaultsRaw = extractFunctionBody(rawSource, "whisper_full_default_params");
  assert.match(defaultsRaw, /\.vad\s*=\s*\*\/\s*false\b/);
  const fullWithStateBody = extractFunctionBody(source, "whisper_full_with_state");
  assert.doesNotMatch(fullWithStateBody, /\bwhisper_vad\s*\(/);
});

test("the helper opens every file by its UTF-8 path, also on Windows", () => {
  const source = stripCppCommentsAndStrings(read("scripts/worker-helper/hewn-whisper-helper.cpp"));
  const opener = extractFunctionBody(source, "open_binary");
  assert.match(opener, /from_bytes\(path\)/);
  assert.doesNotMatch(source.replace(opener, ""), /std::ifstream\s+\w+\s*\(|std::ifstream\s*\(/);
});
