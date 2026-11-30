import { existsSync, readdirSync, readFileSync } from "node:fs";
import { basename, join, relative, resolve } from "node:path";

const usage = `Usage: node scripts/check-repo.mjs [--root PATH]
Runs fast static repository checks that enforce project invariants.
Wired into scripts/verify-headless.mjs and CI.`;

function stripSwiftCommentsAndStrings(source) {
  let out = "";
  let i = 0;
  const n = source.length;
  while (i < n) {
    const ch = source[i];
    if (ch === "/" && source[i + 1] === "/") {
      while (i < n && source[i] !== "\n") {
        out += " ";
        i += 1;
      }
    } else if (ch === "/" && source[i + 1] === "*") {
      let depth = 1;
      out += "  ";
      i += 2;
      while (i < n && depth > 0) {
        if (source[i] === "/" && source[i + 1] === "*") {
          depth += 1;
          out += "  ";
          i += 2;
        } else if (source[i] === "*" && source[i + 1] === "/") {
          depth -= 1;
          out += "  ";
          i += 2;
        } else {
          out += source[i] === "\n" ? "\n" : " ";
          i += 1;
        }
      }
    } else if (source.startsWith('"""', i)) {
      out += "   ";
      i += 3;
      while (i < n && !source.startsWith('"""', i)) {
        if (source[i] === "\\" && i + 1 < n) {
          out += "  ";
          i += 2;
        } else {
          out += source[i] === "\n" ? "\n" : " ";
          i += 1;
        }
      }
      if (i < n) {
        out += "   ";
        i += 3;
      }
    } else if (ch === '"') {
      out += " ";
      i += 1;
      while (i < n && source[i] !== '"') {
        if (source[i] === "\\" && i + 1 < n) {
          out += "  ";
          i += 2;
        } else {
          out += source[i] === "\n" ? "\n" : " ";
          i += 1;
        }
      }
      if (i < n) {
        out += " ";
        i += 1;
      }
    } else {
      out += ch;
      i += 1;
    }
  }
  return out;
}

function stripJSComments(source) {
  let out = "";
  let i = 0;
  const n = source.length;
  while (i < n) {
    const ch = source[i];
    if (ch === "/" && source[i + 1] === "/") {
      while (i < n && source[i] !== "\n") {
        out += " ";
        i += 1;
      }
    } else if (ch === "/" && source[i + 1] === "*") {
      out += "  ";
      i += 2;
      while (i < n && !(source[i] === "*" && source[i + 1] === "/")) {
        out += source[i] === "\n" ? "\n" : " ";
        i += 1;
      }
      if (i < n) {
        out += "  ";
        i += 2;
      }
    } else if (ch === '"' || ch === "'" || ch === "`") {
      const quote = ch;
      out += ch;
      i += 1;
      while (i < n && source[i] !== quote) {
        if (source[i] === "\\" && i + 1 < n) {
          out += source.slice(i, i + 2);
          i += 2;
        } else {
          out += source[i];
          i += 1;
        }
      }
      if (i < n) {
        out += source[i];
        i += 1;
      }
    } else {
      out += ch;
      i += 1;
    }
  }
  return out;
}

function lineAt(source, index) {
  let line = 1;
  for (let i = 0; i < index; i += 1) {
    if (source[i] === "\n") line += 1;
  }
  return line;
}

function findSwiftFunctionBlocks(cleaned) {
  const blocks = [];
  const headerRe = /\b(?:func\s+(\w+)|init(?:[?!])?)\b/g;
  for (const match of cleaned.matchAll(headerRe)) {
    const start = match.index;
    if (start > 0 && cleaned[start - 1] === ".") continue;
    const lineStart = cleaned.lastIndexOf("\n", start - 1) + 1;
    const prefix = cleaned.slice(lineStart, start).trim();
    // Declaration prefixes only contain modifiers/attributes, never expression punctuation.
    if (/[=(,:.[\]]/.test(prefix)) continue;

    let i = start + match[0].length;
    while (i < cleaned.length && /\s/.test(cleaned[i])) i += 1;
    // Skip optional generic parameter list <...>
    if (cleaned[i] === "<") {
      let angle = 1;
      i += 1;
      while (i < cleaned.length && angle > 0) {
        if (cleaned[i] === "<") angle += 1;
        else if (cleaned[i] === ">") angle -= 1;
        i += 1;
      }
      while (i < cleaned.length && /\s/.test(cleaned[i])) i += 1;
    }
    if (cleaned[i] !== "(") continue;
    let paren = 1;
    i += 1;
    while (i < cleaned.length && paren > 0) {
      if (cleaned[i] === "(") paren += 1;
      else if (cleaned[i] === ")") paren -= 1;
      i += 1;
    }
    // Scan return type / throws / where clause until the body opening brace.
    while (i < cleaned.length && cleaned[i] !== "{" && cleaned[i] !== ";" && cleaned[i] !== "}") {
      i += 1;
    }
    if (cleaned[i] !== "{") continue;
    const brace = i;
    let depth = 1;
    let end = brace + 1;
    while (end < cleaned.length && depth > 0) {
      if (cleaned[end] === "{") depth += 1;
      else if (cleaned[end] === "}") depth -= 1;
      end += 1;
    }
    blocks.push({
      name: match[1] ?? "init",
      line: lineAt(cleaned, start),
      start,
      brace,
      end,
      body: cleaned.slice(brace, end),
    });
  }
  // Keep outermost func/init blocks so nested helper funcs inherit their enclosing function's guard.
  return blocks.filter(block => !blocks.some(other => other.brace < block.start && block.start < other.end));
}

function checkWindowTests(root, errors) {
  const dir = join(root, "Tests/tncodeTests");
  const files = readdirSync(dir).filter(name => name.endsWith(".swift") && name !== "TestDesktop.swift").sort();
  const baseNames = ["NSWindow", "NSPanel", "NSWindowController", "NSPopover", "NSOpenPanel", "NSSavePanel", "NSAlert"];

  for (const file of files) {
    const fullPath = join(dir, file);
    const relPath = relative(root, fullPath);
    const raw = readFileSync(fullPath, "utf8");
    const cleaned = stripSwiftCommentsAndStrings(raw);
    const subclasses = Array.from(cleaned.matchAll(/\bclass\s+(\w+)\s*:\s*(?:NSWindow|NSPanel)\b/g), m => m[1]);
    const ctorNames = [...baseNames, ...subclasses].map(name => name.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"));
    const windowCallRe = new RegExp(`\\b(?:${ctorNames.join("|")})\\s*\\(|\\bfinishLaunching\\s*\\(`, "g");

    const matches = Array.from(cleaned.matchAll(windowCallRe));
    if (matches.length === 0) continue;

    const blocks = findSwiftFunctionBlocks(cleaned);
    const coveredIndices = new Set();

    for (const block of blocks) {
      const firstCall = block.body.match(windowCallRe);
      if (!firstCall) continue;
      for (const match of matches) {
        if (match.index >= block.brace && match.index < block.end) coveredIndices.add(match.index);
      }
      const callIndex = block.body.search(windowCallRe);
      const guardIndex = block.body.search(/\brequireTestDesktop\s*\(/);
      if (guardIndex === -1 || guardIndex > callIndex) {
        const callLine = lineAt(cleaned, block.brace + callIndex);
        errors.push(
          `${relPath}:${callLine}: ${block.name} calls ${firstCall[0].trim()} without an earlier \`try requireTestDesktop()\` ` +
          `(define/call it via Tests/tncodeTests/TestDesktop.swift, or use DesignSnapshotSession.open() for opt-in design snapshots).`
        );
      }
    }

    for (const match of matches) {
      if (coveredIndices.has(match.index)) continue;
      const line = lineAt(cleaned, match.index);
      errors.push(
        `${relPath}:${line}: ${match[0].trim()} appears outside a function guarded by \`try requireTestDesktop()\` ` +
        `(Tests/tncodeTests/TestDesktop.swift).`
      );
    }
  }
}

function checkDesktopScripts(root, errors) {
  const dir = join(root, "scripts");
  const excluded = new Set([
    "build-app.sh",
    "bundle-notices.mjs",
    "check-repo.mjs",
    "verify-default-telemetry.mjs",
    "verify-headless.mjs",
  ]);
  const entries = readdirSync(dir, { withFileTypes: true })
    .filter(entry => entry.isFile() && !excluded.has(entry.name) && (entry.name.endsWith(".mjs") || entry.name.endsWith(".swift")))
    .map(entry => entry.name)
    .sort();

  const appOrDesktopRe = /Contents\/MacOS\/tncode|tncode(?:\s+Dev)?\.app|\/usr\/bin\/open\b|verify-app\.mjs|AXUIElement|scripts\/ax\.swift|\bexecFileSync\(\s*(?:ax|driver)\b|\brun\(\s*ax\b|\bexec\(\s*driver\b/;

  for (const name of entries) {
    const fullPath = join(dir, name);
    const relPath = relative(root, fullPath);
    const raw = readFileSync(fullPath, "utf8");

    if (name.endsWith(".mjs")) {
      const cleaned = stripJSComments(raw);
      const isLibraryOnly = /\bexport\s+(?:async\s+)?(?:function|const|class)\b/.test(cleaned) && !/\bprocess\.argv\b/.test(cleaned);
      if (isLibraryOnly) continue;
      if (!appOrDesktopRe.test(cleaned)) continue;

      const importsGuard = /import\s*\{[^}]*\brequireDedicatedDesktop\b[^}]*\}\s*from\s*["']\.\/fixtures\/desktop-session\.mjs["']/.test(cleaned);
      const unconditionalCall = /^\s*requireDedicatedDesktop\(\s*\)\s*;?\s*$/m.test(cleaned);
      if (!importsGuard || !unconditionalCall) {
        errors.push(
          `${relPath}: launches tncode.app or drives macOS UI without an unconditional top-level \`requireDedicatedDesktop();\` ` +
          `imported from scripts/fixtures/desktop-session.mjs.`
        );
      }
    } else if (name.endsWith(".swift")) {
      const cleaned = stripSwiftCommentsAndStrings(raw);
      if (!appOrDesktopRe.test(raw)) continue;
      const checksEnv = /TNCODE_TEST_DESKTOP/.test(raw) && /"dedicated"/.test(raw);
      if (!checksEnv) {
        errors.push(
          `${relPath}: interacts with the live macOS desktop without checking \`ProcessInfo.processInfo.environment["TNCODE_TEST_DESKTOP"] == "dedicated"\`.`
        );
      }
      void cleaned;
    }
  }
}

function checkKeyMonitors(root, errors) {
  const dir = join(root, "Sources/tncode");
  if (!existsSync(dir)) return;
  const allowed = new Set(["WindowKeyMonitor.swift", "T3Popup.swift"]);
  const files = readdirSync(dir).filter(name => name.endsWith(".swift") && !allowed.has(name)).sort();
  const keyDownMonitorRe = /\badd(?:Local|Global)MonitorForEvents\s*\(\s*matching\s*:\s*[^)]*\.keyDown\b/g;

  for (const file of files) {
    const fullPath = join(dir, file);
    const relPath = relative(root, fullPath);
    const cleaned = stripSwiftCommentsAndStrings(readFileSync(fullPath, "utf8"));
    for (const match of cleaned.matchAll(keyDownMonitorRe)) {
      const line = lineAt(cleaned, match.index);
      errors.push(
        `${relPath}:${line}: raw \`.keyDown\` event monitor bypasses \`T3PopupStack\`; ` +
        `use \`WindowKeyMonitor\` or \`WindowKeyMonitor.observeKeys\` from Sources/tncode/WindowKeyMonitor.swift.`
      );
    }
  }
}

export function checkRepo(root = resolve(import.meta.dirname, "..")) {
  const errors = [];
  checkWindowTests(root, errors);
  checkDesktopScripts(root, errors);
  checkKeyMonitors(root, errors);
  return errors;
}

if (import.meta.url === `file://${process.argv[1]}` || basename(process.argv[1] ?? "") === "check-repo.mjs") {
  const args = process.argv.slice(2);
  let root = resolve(import.meta.dirname, "..");
  if (args.includes("--help") || args.includes("-h")) {
    console.log(usage);
    process.exit(0);
  }
  for (let i = 0; i < args.length; i += 1) {
    if (args[i] === "--root" && args[i + 1]) {
      root = resolve(args[i + 1]);
      i += 1;
    } else {
      console.error(usage);
      process.exit(2);
    }
  }
  const errors = checkRepo(root);
  if (errors.length > 0) {
    console.error(`Repository invariant check failed (${errors.length} issue${errors.length === 1 ? "" : "s"}):`);
    for (const error of errors) console.error(`- ${error}`);
    process.exit(1);
  }
  console.log("Repository invariant checks passed.");
}
