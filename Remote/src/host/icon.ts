import { crc32, deflateSync } from "node:zlib";

// The Home Screen icon, drawn here so the app ships no image for it: a prompt mark, `>_`, on the app's canvas,
// black, or blue for a Dev build.

const icons = new Map<string, Buffer>();

export function icon(size: number, dev = false): Buffer {
  const key = `${size}-${dev}`;
  let drawn = icons.get(key);
  if (!drawn) {
    drawn = drawIcon(size, dev);
    icons.set(key, drawn);
  }
  return drawn;
}

type Point = [number, number];
type Color = [number, number, number];

function drawIcon(size: number, dev: boolean) {
  const background: Color = dev ? [11, 31, 58] : [0, 0, 0];
  const ink: Color = [245, 245, 245];
  const accent: Color = [81, 162, 255];
  const stroke = 0.045;
  // In a unit square: the chevron's two strokes, then the underscore.
  const segments: [Point, Point, Color][] = [
    [[0.27, 0.34], [0.46, 0.5], ink], [[0.46, 0.5], [0.27, 0.66], ink], [[0.54, 0.66], [0.74, 0.66], accent],
  ];
  const row = size * 3 + 1;
  const pixels = Buffer.alloc(row * size);
  for (let y = 0; y < size; y += 1) {
    for (let x = 0; x < size; x += 1) {
      const point: Point = [(x + 0.5) / size, (y + 0.5) / size];
      let color: number[] = background;
      for (const [start, end, paint] of segments) {
        // One pixel of soft edge.
        const cover = Math.min(1, Math.max(0, (stroke - distance(point, start, end)) * size + 0.5));
        color = color.map((channel, index) => channel + ((paint[index] ?? 0) - channel) * cover);
      }
      pixels.set(color.map(Math.round), y * row + 1 + x * 3);
    }
  }
  const header = Buffer.alloc(13);
  header.writeUInt32BE(size, 0);
  header.writeUInt32BE(size, 4);
  header.set([8, 2, 0, 0, 0], 8);
  return Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk("IHDR", header),
    chunk("IDAT", deflateSync(pixels)), chunk("IEND", Buffer.alloc(0))]);
}

function distance([px, py]: Point, [ax, ay]: Point, [bx, by]: Point) {
  const dx = bx - ax;
  const dy = by - ay;
  const along = Math.min(1, Math.max(0, ((px - ax) * dx + (py - ay) * dy) / (dx * dx + dy * dy)));
  return Math.hypot(px - ax - dx * along, py - ay - dy * along);
}

function chunk(type: string, data: Buffer) {
  const body = Buffer.concat([Buffer.from(type), data]);
  const frame = Buffer.alloc(8 + body.length);
  frame.writeUInt32BE(data.length, 0);
  body.copy(frame, 4);
  frame.writeUInt32BE(crc32(body), 4 + body.length);
  return frame;
}
