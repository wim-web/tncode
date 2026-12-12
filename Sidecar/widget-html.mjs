import { closeSync, constants, fstatSync, lstatSync, openSync, readSync, realpathSync } from "node:fs";
import { dirname, extname, isAbsolute, relative, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { html, parse } from "parse5";

export const maxWidgetCharacters = 400_000;
const maxWidgetBytes = 8 * 1024 * 1024;
const htmlSizeError = "The widget HTML must be at most 400,000 characters.";
const widgetSizeError = "The widget HTML with embedded images must be at most 8 MiB.";
const fullAccessError = "Local widget files require Full access. In other modes use widget_code with data URLs or inline SVG.";
const workspaceError = "Local widget files must stay inside the thread workspace.";
const darwinNoFollowAny = 0x20000000;
const fileFlags = constants.O_RDONLY | constants.O_NONBLOCK |
  (process.platform === "darwin" ? darwinNoFollowAny : constants.O_NOFOLLOW);

function isInside(folder, filename) {
  const path = relative(folder, filename);
  return path !== ".." && !path.startsWith(".." + sep) && !isAbsolute(path);
}

function readWorkspaceFile(cwd, root, filename, maxBytes, sizeError) {
  if (!isInside(cwd, filename) && !isInside(root, filename)) throw new Error(workspaceError);
  function fileOperation(operation) {
    try {
      return operation();
    } catch {
      throw new Error("Could not read local widget file " + JSON.stringify(relative(cwd, filename).slice(0, 150)) + ".");
    }
  }
  const resolved = fileOperation(() => realpathSync(filename));
  if (!isInside(root, resolved)) throw new Error(workspaceError);
  const before = fileOperation(() => lstatSync(resolved));
  if (!before.isFile()) throw new Error("Local widget files must be regular files.");
  const fd = fileOperation(() => openSync(resolved, fileFlags));
  try {
    const opened = fileOperation(() => fstatSync(fd));
    if (!opened.isFile() || opened.dev !== before.dev || opened.ino !== before.ino) {
      throw new Error("The local widget file changed while opening it.");
    }
    if (process.platform === "linux" && !isInside(root, fileOperation(() => realpathSync("/proc/self/fd/" + fd)))) {
      throw new Error(workspaceError);
    }
    if (opened.size > maxBytes) throw new Error(sizeError);

    const bytes = Buffer.allocUnsafe(opened.size + 1);
    let offset = 0;
    while (offset < bytes.length) {
      const count = fileOperation(() => readSync(fd, bytes, offset, bytes.length - offset, offset));
      if (!count) break;
      offset += count;
    }
    if (offset !== opened.size) throw new Error("The local widget file changed while reading it.");
    return bytes.subarray(0, offset);
  } finally {
    closeSync(fd);
  }
}

function localImagePath(value) {
  const src = value?.replace(/[\t\r\n]/g, "").trim();
  if (!src || /^(?:[/\\]{2}|[#?])/.test(src)) return;
  try {
    if (/^file:/i.test(src)) return fileURLToPath(src);
    if (/^[a-z][a-z\d+.-]*:/i.test(src)) return;
    return decodeURIComponent(src.split(/[?#]/, 1)[0]);
  } catch {
    throw new Error("Give the local widget image a valid file path.");
  }
}

function imageMimeType(bytes) {
  if (bytes.subarray(0, 8).toString("hex") === "89504e470d0a1a0a") return "image/png";
  if (bytes.subarray(0, 3).toString("hex") === "ffd8ff") return "image/jpeg";
  if (/^GIF8[79]a/.test(bytes.subarray(0, 6).toString("latin1"))) return "image/gif";
  if (bytes.toString("latin1", 0, 4) === "RIFF" && bytes.toString("latin1", 8, 12) === "WEBP") return "image/webp";
  throw new Error("Local widget images must be PNG, JPEG, WebP or GIF.");
}

export function widgetHTML({ cwd, toolPermission, code, path }) {
  let root;
  function readLocal(filename, maxBytes, sizeError) {
    if (toolPermission !== "fullAccess" || !cwd) throw new Error(fullAccessError);
    root ??= realpathSync(cwd);
    if (filename.includes("\0")) throw new Error("Give the local widget file a valid path.");
    return readWorkspaceFile(cwd, root, filename, maxBytes, sizeError);
  }

  let base = cwd;
  if (path !== undefined) {
    if (toolPermission !== "fullAccess") throw new Error(fullAccessError);
    if (![".html", ".htm"].includes(extname(path).toLowerCase())) throw new Error("Give the widget an .html or .htm file.");
    const filename = resolve(cwd, path);
    base = dirname(filename);
    const bytes = readLocal(filename, maxWidgetCharacters * 4 + 3, htmlSizeError);
    try {
      code = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
    } catch {
      throw new Error("The widget HTML file must be UTF-8.");
    }
  }
  if (!code.trim()) throw new Error("The widget HTML is empty.");
  if (!code.isWellFormed() || /[\x00-\x08\x0B\x0E-\x1F\x7F]/.test(code)) throw new Error("Give the widget valid HTML text.");
  if (code.length > maxWidgetCharacters && [...code].length > maxWidgetCharacters) throw new Error(htmlSizeError);

  const images = [];
  let size = Buffer.byteLength(code);
  const nodes = [parse(code, { sourceCodeLocationInfo: true })];
  while (nodes.length) {
    const node = nodes.pop();
    for (const child of node.childNodes ?? []) nodes.push(child);
    if (node.content) nodes.push(node.content);
    if (node.tagName !== "img" || node.namespaceURI !== html.NS.HTML) continue;
    const location = node.sourceCodeLocation?.attrs?.src;
    const src = localImagePath(node.attrs.find(({ name }) => name === "src")?.value);
    if (!location || !src) continue;
    const { startOffset: start, endOffset: end } = location;
    size -= Buffer.byteLength(code.slice(start, end));
    images.push({ src, start, end });
  }
  if (!images.length) return code;

  const dataURLs = new Map();
  const parts = [];
  let offset = 0;
  for (const { src, start, end } of images.sort((a, b) => a.start - b.start)) {
    if (toolPermission !== "fullAccess" || !base) throw new Error(fullAccessError);
    const filename = resolve(base, src);
    let dataURL = dataURLs.get(filename);
    if (dataURL === undefined) {
      const bytes = readLocal(filename, maxWidgetBytes / 4 * 3, widgetSizeError);
      dataURL = "data:" + imageMimeType(bytes) + ";base64," + bytes.toString("base64");
      dataURLs.set(filename, dataURL);
    }
    const attribute = 'src="' + dataURL + '"';
    size += attribute.length;
    if (size > maxWidgetBytes) throw new Error(widgetSizeError);
    parts.push(code.slice(offset, start), attribute);
    offset = end;
  }
  parts.push(code.slice(offset));
  return parts.join("");
}
