import { existsSync, readdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { basename, dirname, join, relative } from "node:path";

const [resources, nodeBinary] = process.argv.slice(2);
const entries = [];
const noticeName = /^(?:licen[cs]e|copying|copyright(?:notice)?|notice|third[-_ ]party[-_ ](?:licen[cs]es|notices))(?:$|[._ -])/i;

function json(path) {
  return JSON.parse(readFileSync(path, "utf8"));
}

function textFile(path, file = basename(path)) {
  const text = readFileSync(path, "utf8");
  return text.trim() ? [{ file, text }] : [];
}

function noticeFiles(root, dir = root, noticeFolder = false) {
  return readdirSync(dir, { withFileTypes: true }).flatMap((item) => {
    const path = join(dir, item.name);
    const isNotice = noticeFolder || noticeName.test(item.name);
    if (item.isDirectory() && item.name !== "node_modules") {
      return noticeFiles(root, path, isNotice);
    }
    return item.isFile() && isNotice ? textFile(path, relative(root, path)) : [];
  });
}

function installedPackages(root, dir = root) {
  if (!existsSync(dir)) return;
  for (const item of readdirSync(dir, { withFileTypes: true })) {
    if (!item.isDirectory() || item.name.startsWith(".")) continue;
    const path = join(dir, item.name);
    if (item.name.startsWith("@")) {
      installedPackages(root, path);
      continue;
    }
    if (existsSync(join(path, "package.json"))) packageEntry(relative(root, path), path);
    installedPackages(root, join(path, "node_modules"));
  }
}

function packageEntry(id, path) {
  const { name, version, license } = json(join(path, "package.json"));
  entries.push({
    id, name, version,
    license: typeof license === "string" ? license : license?.type,
    texts: noticeFiles(path).sort((a, b) => a.file.localeCompare(b.file)),
  });
}

// SwiftTerm is the macOS app's linked Swift package. Other pins are for
// SwiftTerm's tools and platform-conditional targets.
const swiftTerm = json("Package.resolved").pins.find(({ identity }) => identity === "swiftterm");
const swiftLicense = ".build/checkouts/SwiftTerm/LICENSE";
entries.push({
  id: "swiftterm", name: "SwiftTerm", version: swiftTerm?.state.version,
  texts: existsSync(swiftLicense) ? textFile(swiftLicense) : [],
});

// The interface follows T3 Code's design and reuses its English and Japanese copy.
entries.push({
  id: "t3code", name: "T3 Code", version: "0.1.12", license: "MIT",
  texts: textFile("ThirdPartyNotices/T3-Code.txt", "LICENSE"),
});
entries.push({
  id: "gemoji", name: "GitHub Emoji", version: "fadaeaf1", license: "MIT",
  texts: textFile("ThirdPartyNotices/Gemoji.txt", "LICENSE"),
});

// Lucide's icons are drawn from the outlines in Sources/tncode/LucideIcons.generated.swift.
entries.push({
  id: "lucide", name: "Lucide", version: "0.564.0", license: "ISC",
  texts: textFile("ThirdPartyNotices/Lucide.txt", "LICENSE"),
});

const nodeLicense = join(dirname(realpathSync(nodeBinary)), "..", "LICENSE");
entries.push({
  id: "node", name: "Node.js", version: process.versions.node,
  texts: existsSync(nodeLicense) ? textFile(nodeLicense) : [],
});

installedPackages(join(resources, "Sidecar", "node_modules"));
// The remote access page is built into the app; its build lists the packages that went into it.
for (const path of json("Remote/dist/bundled-packages.json")) packageEntry(`remote/${path}`, join("Remote", path));
entries.sort((a, b) => a.name.localeCompare(b.name) || a.id.localeCompare(b.id));
writeFileSync(join(resources, "ThirdPartyNotices.json"), JSON.stringify(entries) + "\n");
