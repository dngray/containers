#!/usr/bin/env node
// apps/opencode/extract-web-assets.mjs
//
// Materialize the Rune Web bundle that OpenCode v2 embeds in its official
// binary as an AppArchive, for use as OPENCODE_WEB_DIR during a source build.
//
// v2.6.1 moved the web UI to Rune Web and stopped compiling it from source in
// packages/cli/script/build.ts: buildAppArchive() now requires a prebuilt
// bundle (index.html, boot.js, app.js, app_bg.wasm) from OPENCODE_WEB_DIR or
// packages/desktop/target/web, and --skip-web-ui only embeds an empty archive.
// The official @opencode/cli-linux-x64 package carries the release's own
// bundle inside its executable, so we extract that verified artifact rather
// than depending on Rune/pwsh tooling in the build image.
//
// Archive layout (packages/cli/src/app-archive.ts): a little-endian u32 index
// length, a JSON index mapping each asset path to [offset, length] within the
// brotli-compressed body, then the body bytes. The archive is embedded as a
// binary file and is not length-prefixed at the outer level; we locate it by
// its JSON index prefix and validate the header, every span, and the required
// assets before writing anything.
//
// Usage: extract-web-assets.mjs <official-opencode-binary> <output-dir>
// Works under Node.js and Bun (node:zlib is available in both).

import { brotliDecompressSync } from "node:zlib"
import { existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs"
import path from "node:path"

const MARKER = Buffer.from('{"LICENSE":', "utf8")
const REQUIRED = ["index.html", "boot.js", "app.js", "app_bg.wasm"]
const SKIP = (key) => key.endsWith(".br") || key.endsWith(".map") || key === "SHA256SUMS"

function fail(message) {
  console.error(`extract-web-assets: ${message}`)
  process.exit(1)
}

function isSafeKey(key) {
  if (!key || key.includes("\\") || key.includes("\0")) return false
  const segments = key.split("/")
  if (segments.some((segment) => segment === "" || segment === "." || segment === "..")) return false
  return path.posix.normalize(key) === key
}

function findArchive(binary) {
  let from = 0
  while (true) {
    const indexStart = binary.indexOf(MARKER, from)
    if (indexStart === -1) return undefined
    from = indexStart + 1
    if (indexStart < 4) continue

    const indexLength = binary.readUInt32LE(indexStart - 4)
    if (indexLength === 0 || indexStart + indexLength > binary.length) continue

    let index
    try {
      index = JSON.parse(binary.subarray(indexStart, indexStart + indexLength).toString("utf8"))
    } catch {
      continue
    }
    if (!index || typeof index !== "object" || Array.isArray(index)) continue

    const bodyStart = indexStart + indexLength
    const entries = []
    let valid = true
    for (const [key, span] of Object.entries(index)) {
      if (!isSafeKey(key)) {
        valid = false
        break
      }
      if (
        !Array.isArray(span) ||
        span.length !== 2 ||
        !Number.isInteger(span[0]) ||
        !Number.isInteger(span[1]) ||
        span[0] < 0 ||
        span[1] < 0 ||
        bodyStart + span[0] + span[1] > binary.length
      ) {
        valid = false
        break
      }
      entries.push([key, bodyStart + span[0], span[1]])
    }
    if (!valid) continue
    if (REQUIRED.some((key) => !Object.prototype.hasOwnProperty.call(index, key))) continue
    return entries
  }
}

const [binaryPath, outputPath] = process.argv.slice(2)
if (!binaryPath || !outputPath || process.argv.length !== 4) {
  fail("usage: extract-web-assets.mjs <official-opencode-binary> <output-dir>")
}

const resolvedOutput = path.resolve(outputPath)
if (resolvedOutput === path.parse(resolvedOutput).root) {
  fail(`refusing to use filesystem root as output directory: ${resolvedOutput}`)
}

let binary
try {
  binary = readFileSync(binaryPath)
} catch (error) {
  fail(`cannot read ${binaryPath}: ${error.message}`)
}

const entries = findArchive(binary)
if (!entries) {
  fail(`no AppArchive with required assets (${REQUIRED.join(", ")}) found in ${binaryPath}`)
}

const assets = entries
  .filter(([key]) => !SKIP(key))
  .map(([key, start, length]) => {
    try {
      return [key, brotliDecompressSync(binary.subarray(start, start + length))]
    } catch (error) {
      fail(`cannot decompress ${key}: ${error.message}`)
    }
  })
if (REQUIRED.some((key) => !assets.some(([asset]) => asset === key))) {
  fail(`AppArchive is missing required web assets after filtering: ${REQUIRED.join(", ")}`)
}

const parent = path.dirname(resolvedOutput)
const staging = `${resolvedOutput}.tmp-${process.pid}`
rmSync(staging, { recursive: true, force: true })
mkdirSync(staging, { recursive: true })
try {
  let total = 0
  for (const [key, body] of assets) {
    const target = path.join(staging, ...key.split("/"))
    mkdirSync(path.dirname(target), { recursive: true })
    writeFileSync(target, body)
    total += body.length
  }
  rmSync(resolvedOutput, { recursive: true, force: true })
  renameSync(staging, resolvedOutput)
  console.log(
    `extract-web-assets: extracted ${assets.length} assets (${total} bytes) from ${path.basename(binaryPath)} to ${resolvedOutput}`,
  )
} catch (error) {
  rmSync(staging, { recursive: true, force: true })
  fail(`cannot write ${resolvedOutput}: ${error.message}`)
}
if (!existsSync(path.join(resolvedOutput, "index.html"))) {
  fail(`extraction did not produce index.html in ${resolvedOutput}`)
}
