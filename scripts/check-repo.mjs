import { execFileSync } from "node:child_process";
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

function swiftBlockEnd(source, brace) {
  let depth = 1;
  let end = brace + 1;
  while (end < source.length && depth > 0) {
    if (source[end] === "{") depth += 1;
    else if (source[end] === "}") depth -= 1;
    end += 1;
  }
  return end;
}

function hasEarlierDesktopGuard(beforeCall) {
  const scopes = [false];
  for (const [token] of beforeCall.matchAll(/[{}]|\btry\s+requireTestDesktop\s*\(\s*\)/g)) {
    if (token === "{") scopes.push(false);
    else if (token === "}") scopes.pop();
    else scopes[scopes.length - 1] = true;
  }
  return scopes.includes(true);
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
    const end = swiftBlockEnd(cleaned, brace);
    blocks.push({
      name: match[1] ?? "init",
      start,
      brace,
      end,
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
    const subclassRe = /\bclass\s+(\w+)\s*:\s*(?:AppKit\s*\.\s*)?(?:NSWindow|NSPanel)\b[^{]*\{/g;
    const subclasses = Array.from(cleaned.matchAll(subclassRe), match => {
      const start = match.index + match[0].length - 1;
      return { name: match[1], start, end: swiftBlockEnd(cleaned, start) };
    });
    const ctorNames = [...baseNames, ...subclasses.map(subclass => subclass.name)];
    const windowCallRe = new RegExp([
      String.raw`\b(?:${ctorNames.join("|")})(?:\s*\.\s*init)?\s*\(`,
      String.raw`(?<delegatingInit>\b(?:self|super)\s*\.\s*init\s*\(\s*contentRect\s*:)`,
      String.raw`\bfinishLaunching\s*\(`,
    ].join("|"), "g");

    const matches = Array.from(cleaned.matchAll(windowCallRe)).filter(match =>
      !match.groups.delegatingInit ||
      subclasses.some(({ start, end }) => match.index > start && match.index < end));
    if (matches.length === 0) continue;

    const blocks = findSwiftFunctionBlocks(cleaned);
    const coveredIndices = new Set();

    for (const block of blocks) {
      const calls = matches.filter(match => match.index >= block.brace && match.index < block.end);
      if (calls.length === 0) continue;
      for (const match of calls) coveredIndices.add(match.index);
      const testMethod = block.name.startsWith("test");
      const unguarded = calls.find(call => {
        const beforeCall = cleaned.slice(block.brace + 1, call.index);
        return testMethod
          ? !/^\s*try\s+requireTestDesktop\s*\(\s*\)/.test(beforeCall)
          : !hasEarlierDesktopGuard(beforeCall);
      });
      if (unguarded) {
        const callLine = lineAt(cleaned, unguarded.index);
        const guardLocation = testMethod ? "at the start of the test" : "before the call";
        errors.push(
          `${relPath}:${callLine}: ${block.name} calls ${unguarded[0].trim()}. Call \`try requireTestDesktop()\` ${guardLocation} ` +
          `(Tests/tncodeTests/TestDesktop.swift), or use DesignSnapshotSession.open() for opt-in design snapshots.`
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

// Text takes the Typography settings' families and sizes only through T3Typography (t3Font, t3CodeFont, t3GlyphFont,
// t3BodyText, typography.font(...) and its NSFonts). A fixed system font ignores them.
function checkFonts(root, errors) {
  const dir = join(root, "Sources/tncode");
  if (!existsSync(dir)) return;
  const allowed = new Set(["T3Typography.swift"]);
  const files = readdirSync(dir).filter(name => name.endsWith(".swift") && !allowed.has(name)).sort();
  const styles = "system|largeTitle|title|title2|title3|headline|subheadline|body|callout|footnote|caption|caption2";
  const patterns = [
    new RegExp(`\\.font\\(\\s*(?:Font)?\\.(?:${styles})\\b`, "g"),
    /\.font\s*=\s*(?:Font)?\.system\(/g,
    /\bFont\.system\(/g,
    /\b(?:systemFont|boldSystemFont|monospacedSystemFont|monospacedDigitSystemFont)\(\s*ofSize\s*:/g,
  ];

  for (const file of files) {
    const fullPath = join(dir, file);
    const relPath = relative(root, fullPath);
    const cleaned = stripSwiftCommentsAndStrings(readFileSync(fullPath, "utf8"));
    for (const pattern of patterns) {
      for (const match of cleaned.matchAll(pattern)) {
        const line = lineAt(cleaned, match.index);
        errors.push(
          `${relPath}:${line}: fixed system font ignores Settings › Appearance › Typography; ` +
          `use \`t3Font\`, \`t3CodeFont\`, \`t3BodyText\`, \`t3GlyphFont\` or \`T3Typography\` (Sources/tncode/T3Typography.swift).`
        );
      }
    }
  }
}

// The rows of the chat's lazy stacks show selectable text with SelectableTranscriptText. SwiftUI's
// `.textSelection(.enabled)` lays an AppKit text field over the text, and in a lazy stack's row that field and the
// stack invalidate each other's layout without end: the main thread stays busy and typing lags.
function checkLazyRowTextSelection(root, errors) {
  const dir = join(root, "Sources/tncode");
  if (!existsSync(dir)) return;
  // The files whose views are rows of the main transcript, a side chat or a thread panel.
  const rows = ["ChatMarkdown.swift", "FoundTranscriptText.swift", "QueuedMessagesView.swift", "SecretRequest.swift",
    "SelectableTranscriptText.swift", "SideChatPane.swift", "SubagentTimeline.swift", "ThreadPanel.swift",
    "TranscriptMessageRow.swift", "WorkspaceView.swift"];

  for (const file of rows) {
    const fullPath = join(dir, file);
    if (!existsSync(fullPath)) continue;
    const relPath = relative(root, fullPath);
    const cleaned = stripSwiftCommentsAndStrings(readFileSync(fullPath, "utf8"));
    for (const match of cleaned.matchAll(/\.textSelection\s*\(/g)) {
      const line = lineAt(cleaned, match.index);
      errors.push(
        `${relPath}:${line}: \`.textSelection\` in a file that draws rows of the chat's lazy stacks keeps the ` +
        `main thread laying the transcript out; show selectable text with \`SelectableTranscriptText\` ` +
        `(Sources/tncode/SelectableTranscriptText.swift).`
      );
    }
  }
}

// The code the UI frameworks call into counts itself in the diagnostic log (DiagnosticActivity): what builds a view,
// updates and lays out a view, draws a shape, combines a preference, and each change a model announces. When views
// are built or laid out without end, these are what keeps being called. Their counts are how the log shows the
// loop and names where it runs.
function checkCountedViewWork(root, errors) {
  const dir = join(root, "Sources/tncode");
  if (!existsSync(dir)) return;
  const counts = /^\s*(?:let\s+_\s*=\s*)?DiagnosticActivity\.shared\.count\(/;
  const callbacks = [
    // Anything declared to return `some View`: bodies, modifiers, styles and the functions that build parts.
    { pattern: /(?::|->)\s*some\s+View\s*\{/g, name: () => "<member>", form: "let _ = " },
    { pattern: /\bfunc\s+(updateNSView|updateNSViewController|makeNSView|makeNSViewController|dismantleNSView|dismantleNSViewController|sizeThatFits|placeSubviews)\s*\([^{]*\{/g },
    { pattern: /\bfunc\s+(path)\s*\(\s*in\b[^{]*\{/g },
    { pattern: /\bstatic\s+func\s+(reduce)\s*\(\s*value\b[^{]*\{/g },
    { pattern: /\boverride\s+func\s+(layout|viewDidMoveToWindow)\s*\(\s*\)\s*\{/g },
  ];
  const files = readdirSync(dir).filter(name => name.endsWith(".swift")).sort();
  for (const file of files) {
    const fullPath = join(dir, file);
    const relPath = relative(root, fullPath);
    const cleaned = stripSwiftCommentsAndStrings(readFileSync(fullPath, "utf8"));
    for (const { pattern, name, form } of callbacks) {
      for (const match of cleaned.matchAll(pattern)) {
        const body = cleaned.slice(match.index + match[0].length);
        // A protocol's requirement has no body to count in.
        if (/^\s*get\b/.test(body) || counts.test(body)) continue;
        const member = name ? name() : match[1];
        errors.push(
          `${relPath}:${lineAt(cleaned, match.index)}: this does not count itself; begin it with ` +
          `\`${form ?? ""}DiagnosticActivity.shared.count("<Type>.${member}")\` so that being called without end ` +
          `shows in the diagnostic log (Sources/tncode/DiagnosticActivity.swift).`
        );
      }
    }
    const models = [...cleaned.matchAll(/\bclass\s+\w+[^{]*\bObservableObject\b[^{]*\{/g)].length;
    const counted = [...cleaned.matchAll(/\bcountChanges\s*\(\s*as\s*:/g)].length;
    if (models > counted && file !== "DiagnosticActivity.swift") {
      errors.push(
        `${relPath}: ${models} ObservableObject classes and ${counted} that count their changes; end each one's ` +
        `\`init\` with \`countChanges(as: "<Type> change")\` (Sources/tncode/DiagnosticActivity.swift).`
      );
    }
  }
}

function parseStringsFile(source) {
  const entries = [];
  let i = 0;
  const n = source.length;
  const readQuoted = () => {
    const start = i;
    i += 1; // opening quote
    let value = "";
    while (i < n && source[i] !== '"') {
      if (source[i] === "\\" && i + 1 < n) {
        const next = source[i + 1];
        if (next === "n") value += "\n";
        else if (next === "r") value += "\r";
        else if (next === "t") value += "\t";
        else if (next === '"' || next === "\\") value += next;
        else if ((next === "U" || next === "u") && /^[0-9a-fA-F]{4}/.test(source.slice(i + 2, i + 6))) {
          value += String.fromCharCode(parseInt(source.slice(i + 2, i + 6), 16));
          i += 4;
        } else {
          value += next;
        }
        i += 2;
      } else {
        value += source[i];
        i += 1;
      }
    }
    if (i < n) i += 1; // closing quote
    return { value, start };
  };

  while (i < n) {
    if (/\s/.test(source[i])) {
      i += 1;
    } else if (source[i] === "/" && source[i + 1] === "/") {
      while (i < n && source[i] !== "\n") i += 1;
    } else if (source[i] === "/" && source[i + 1] === "*") {
      i += 2;
      while (i < n && !(source[i] === "*" && source[i + 1] === "/")) i += 1;
      i += 2;
    } else if (source[i] === '"') {
      const key = readQuoted();
      while (i < n && /\s/.test(source[i])) i += 1;
      if (source[i] !== "=") continue;
      i += 1;
      while (i < n && /\s/.test(source[i])) i += 1;
      if (source[i] !== '"') continue;
      const val = readQuoted();
      entries.push({ key: key.value, value: val.value, line: lineAt(source, key.start) });
    } else {
      i += 1;
    }
  }
  return entries;
}

function formatSpecifierSlots(text) {
  const slots = new Map();
  let nextPos = 1;
  const re = /%(?:%|(?:(\d+)\$)?([#+ 0-]*\d*(?:\.\d+)?(?:ll|l|hh|h|z|t|j|q)?[@dDuUxXoOfeEgGcCsSpPaAf]))/g;
  for (const match of text.matchAll(re)) {
    if (match[0] === "%%") continue;
    const pos = match[1] ? Number(match[1]) : nextPos;
    nextPos += 1;
    slots.set(pos, match[2]);
  }
  return slots;
}

function extractSwiftLocalizedCalls(source) {
  const results = [];
  const n = source.length;
  let i = 0;

  const skipBalancedParens = () => {
    let depth = 1;
    i += 1;
    while (i < n && depth > 0) {
      if (source[i] === "/" && source[i + 1] === "/") {
        while (i < n && source[i] !== "\n") i += 1;
      } else if (source[i] === "/" && source[i + 1] === "*") {
        let c = 1;
        i += 2;
        while (i < n && c > 0) {
          if (source[i] === "/" && source[i + 1] === "*") { c += 1; i += 2; }
          else if (source[i] === "*" && source[i + 1] === "/") { c -= 1; i += 2; }
          else i += 1;
        }
      } else if (source[i] === '"') {
        i += 1;
        while (i < n && source[i] !== '"') {
          if (source[i] === "\\" && source[i + 1] === "(") {
            i += 1;
            skipBalancedParens();
          } else if (source[i] === "\\") {
            i += 2;
          } else {
            i += 1;
          }
        }
        if (i < n) i += 1;
      } else if (source[i] === "(") {
        depth += 1;
        i += 1;
      } else if (source[i] === ")") {
        depth -= 1;
        i += 1;
      } else {
        i += 1;
      }
    }
  };

  const readSwiftString = () => {
    const multiline = source.startsWith('"""', i);
    i += multiline ? 3 : 1;
    if (multiline && source[i] === "\n") i += 1;
    const parts = [];
    let current = "";
    while (i < n) {
      if (multiline ? source.startsWith('"""', i) : source[i] === '"') {
        i += multiline ? 3 : 1;
        break;
      }
      if (source[i] === "\\" && source[i + 1] === "(") {
        parts.push({ literal: current });
        current = "";
        i += 1; // point at '('
        skipBalancedParens();
        parts.push({ interpolation: true });
      } else if (source[i] === "\\" && i + 1 < n) {
        const next = source[i + 1];
        if (next === "n") { current += "\n"; i += 2; }
        else if (next === "r") { current += "\r"; i += 2; }
        else if (next === "t") { current += "\t"; i += 2; }
        else if (next === '"' || next === "\\" || next === "'") { current += next; i += 2; }
        else if (next === "u" && source[i + 2] === "{") {
          const close = source.indexOf("}", i + 3);
          if (close !== -1) {
            current += String.fromCodePoint(parseInt(source.slice(i + 3, close), 16));
            i = close + 1;
          } else {
            i += 2;
          }
        } else if (multiline && next === "\n") {
          i += 2;
        } else {
          current += next;
          i += 2;
        }
      } else {
        current += source[i];
        i += 1;
      }
    }
    parts.push({ literal: current });
    if (multiline) {
      // Strip Swift multiline string indentation based on closing delimiter indent.
      const lastLit = parts[parts.length - 1].literal;
      const trailingIndent = lastLit.match(/\n([ \t]*)$/)?.[1] ?? "";
      if (trailingIndent) {
        for (const part of parts) {
          if (part.literal !== undefined) {
            part.literal = part.literal.replaceAll(`\n${trailingIndent}`, "\n");
          }
        }
        parts[0].literal = parts[0].literal.startsWith(trailingIndent)
          ? parts[0].literal.slice(trailingIndent.length) : parts[0].literal;
        parts[parts.length - 1].literal = parts[parts.length - 1].literal.replace(/\n$/, "");
      }
    }
    return parts;
  };

  const callRe = /\b(?:String\s*\(\s*localized\s*:\s*|NSLocalizedString\s*\(\s*)/y;

  while (i < n) {
    if (source[i] === "/" && source[i + 1] === "/") {
      while (i < n && source[i] !== "\n") i += 1;
    } else if (source[i] === "/" && source[i + 1] === "*") {
      let depth = 1;
      i += 2;
      while (i < n && depth > 0) {
        if (source[i] === "/" && source[i + 1] === "*") { depth += 1; i += 2; }
        else if (source[i] === "*" && source[i + 1] === "/") { depth -= 1; i += 2; }
        else i += 1;
      }
    } else if (source[i] === '"') {
      // Skip unrelated string literals so we don't match calls inside strings.
      readSwiftString();
    } else {
      callRe.lastIndex = i;
      const match = callRe.exec(source);
      if (match) {
        const callLine = lineAt(source, i);
        i = callRe.lastIndex;
        if (source[i] === '"') {
          const parts = readSwiftString();
          results.push({ line: callLine, parts });
        }
      } else {
        i += 1;
      }
    }
  }
  return results;
}

function escapeRegex(str) {
  return str.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

function checkLocalization(root, errors) {
  const locDir = join(root, "Localization");
  if (!existsSync(locDir)) return;

  const lprojs = readdirSync(locDir, { withFileTypes: true })
    .filter(entry => entry.isDirectory() && entry.name.endsWith(".lproj"))
    .map(entry => entry.name)
    .sort();

  const tables = new Map();

  for (const lproj of lprojs) {
    const file = join(locDir, lproj, "Localizable.strings");
    if (!existsSync(file)) continue;
    const relPath = relative(root, file);

    if (process.platform === "darwin" && existsSync("/usr/bin/plutil")) {
      try {
        execFileSync("/usr/bin/plutil", ["-lint", "-s", file], { encoding: "utf8", stdio: "pipe" });
      } catch (error) {
        const detail = (error.stderr || error.stdout || error.message).trim();
        errors.push(`${relPath}: plutil -lint failed: ${detail}`);
      }
    }

    const raw = readFileSync(file, "utf8");
    const entries = parseStringsFile(raw);
    const seen = new Map();
    for (const entry of entries) {
      if (seen.has(entry.key)) {
        errors.push(
          `${relPath}:${entry.line}: duplicate localization key ${JSON.stringify(entry.key)} ` +
          `(first defined at line ${seen.get(entry.key)}). Remove the duplicate entry.`
        );
      } else {
        seen.set(entry.key, entry.line);
      }
      const keySlots = formatSpecifierSlots(entry.key);
      const valSlots = formatSpecifierSlots(entry.value);
      const sameSlots = keySlots.size === valSlots.size
        && Array.from(keySlots.entries()).every(([pos, spec]) => valSlots.get(pos) === spec);
      if (!sameSlots) {
        errors.push(
          `${relPath}:${entry.line}: format specifiers for ${JSON.stringify(entry.key)} do not match its translation ` +
          `${JSON.stringify(entry.value)}.`
        );
      }
    }
    tables.set(lproj, seen);
  }

  const jaKeys = tables.get("ja.lproj");
  const sourcesDir = join(root, "Sources/tncode");
  if (!jaKeys || !existsSync(sourcesDir)) return;
  const jaKeyList = Array.from(jaKeys.keys());

  const swiftFiles = readdirSync(sourcesDir).filter(name => name.endsWith(".swift")).sort();
  for (const file of swiftFiles) {
    const fullPath = join(sourcesDir, file);
    const relPath = relative(root, fullPath);
    const raw = readFileSync(fullPath, "utf8");
    for (const call of extractSwiftLocalizedCalls(raw)) {
      const hasInterpolation = call.parts.some(p => p.interpolation);
      if (!hasInterpolation) {
        const key = call.parts.map(p => p.literal ?? "").join("");
        if (key && !jaKeys.has(key)) {
          errors.push(
            `${relPath}:${call.line}: missing Japanese translation for ${JSON.stringify(key)} ` +
            `in Localization/ja.lproj/Localizable.strings.`
          );
        }
      } else {
        const pattern = new RegExp(
          "^" + call.parts.map(p =>
            p.interpolation
              ? "%(?:\\d+\\$)?[#+ 0-]*\\d*(?:\\.\\d+)?(?:ll|l|hh|h|z|t|j|q)?[@dDuUxXoOfeEgGcCsSpPaAf]"
              : escapeRegex(p.literal.replaceAll("%", "%%"))
          ).join("") + "$"
        );
        if (!jaKeyList.some(k => pattern.test(k))) {
          const display = call.parts.map(p => (p.interpolation ? "%@" : p.literal)).join("");
          errors.push(
            `${relPath}:${call.line}: missing Japanese translation matching ${JSON.stringify(display)} ` +
            `in Localization/ja.lproj/Localizable.strings.`
          );
        }
      }
    }
  }
}

export function checkRepo(root = resolve(import.meta.dirname, "..")) {
  const errors = [];
  checkWindowTests(root, errors);
  checkDesktopScripts(root, errors);
  checkKeyMonitors(root, errors);
  checkFonts(root, errors);
  checkLazyRowTextSelection(root, errors);
  checkCountedViewWork(root, errors);
  checkLocalization(root, errors);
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
