// Minimal PNG reader for the bench's own captures (screencapture, simctl io screenshot): 8-bit
// grayscale, RGB, RGBA, gray+alpha, non-interlaced. Enough to tell a blank capture from a real one
// and to see whether two consecutive captures show the same thing (content has settled).

import zlib from "node:zlib";

const SIG = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
const CHANNELS = { 0: 1, 2: 3, 4: 2, 6: 4 };

/// { width, height, channels, data } with `data` the unfiltered pixel bytes, row after row.
/// Throws on anything this reader does not handle (palette, 16-bit, interlaced).
export function decodePng(buf) {
  if (!Buffer.isBuffer(buf) || buf.length < 8 || !buf.subarray(0, 8).equals(SIG)) throw new Error("not a PNG");
  let off = 8, ihdr = null;
  const idat = [];
  while (off + 8 <= buf.length) {
    const len = buf.readUInt32BE(off);
    const type = buf.toString("latin1", off + 4, off + 8);
    const body = buf.subarray(off + 8, off + 8 + len);
    if (type === "IHDR") ihdr = { width: body.readUInt32BE(0), height: body.readUInt32BE(4), depth: body[8], color: body[9], interlace: body[12] };
    else if (type === "IDAT") idat.push(body);
    else if (type === "IEND") break;
    off += 12 + len;
  }
  if (!ihdr) throw new Error("PNG without IHDR");
  const channels = CHANNELS[ihdr.color];
  if (ihdr.depth !== 8 || !channels || ihdr.interlace !== 0) throw new Error(`PNG kind not handled (depth ${ihdr.depth}, color ${ihdr.color}, interlace ${ihdr.interlace})`);
  const raw = zlib.inflateSync(Buffer.concat(idat));
  const { width, height } = ihdr;
  const stride = width * channels;
  const data = Buffer.alloc(stride * height);
  for (let y = 0; y < height; y++) {
    const filter = raw[y * (stride + 1)];
    const src = y * (stride + 1) + 1;
    const dst = y * stride;
    for (let x = 0; x < stride; x++) {
      const a = x >= channels ? data[dst + x - channels] : 0;
      const b = y > 0 ? data[dst - stride + x] : 0;
      const c = x >= channels && y > 0 ? data[dst - stride + x - channels] : 0;
      let v = raw[src + x];
      switch (filter) {
        case 0: break;
        case 1: v += a; break;
        case 2: v += b; break;
        case 3: v += (a + b) >> 1; break;
        case 4: { const p = a + b - c, pa = Math.abs(p - a), pb = Math.abs(p - b), pc = Math.abs(p - c); v += pa <= pb && pa <= pc ? a : pb <= pc ? b : c; break; }
        default: throw new Error(`PNG filter ${filter} on row ${y}`);
      }
      data[dst + x] = v & 0xff;
    }
  }
  return { width, height, channels, data };
}

/// Color channels of one pixel (alpha dropped), as [r, g, b].
function rgb(img, i) {
  const o = i * img.channels;
  if (img.channels <= 2) return [img.data[o], img.data[o], img.data[o]];
  return [img.data[o], img.data[o + 1], img.data[o + 2]];
}

/// True when the picture is one flat color (every sampled pixel within `tolerance` of the first):
/// a white or black capture of a window that was not drawn yet. Samples about 40 000 pixels.
export function isBlank(img, tolerance = 6) {
  const n = img.width * img.height;
  if (!n) return true;
  const step = Math.max(1, Math.floor(n / 40_000));
  const [r0, g0, b0] = rgb(img, 0);
  for (let i = 0; i < n; i += step) {
    const [r, g, b] = rgb(img, i);
    if (Math.abs(r - r0) > tolerance || Math.abs(g - g0) > tolerance || Math.abs(b - b0) > tolerance) return false;
  }
  return true;
}

/// Share of pixels (0..1) that differ by more than `tolerance` on any color channel. Pictures of
/// different sizes differ completely (1). Every pixel is compared: a caret is a few pixels wide.
export function diffFraction(a, b, tolerance = 8) {
  if (a.width !== b.width || a.height !== b.height) return 1;
  const n = a.width * a.height;
  // Color channels only: gray (+alpha) compares one byte, RGB(A) three.
  const ca = a.channels, cb = b.channels, k = Math.min(ca, cb) >= 3 ? 3 : 1;
  const da = a.data, db = b.data;
  let diff = 0;
  for (let i = 0; i < n; i++) {
    const oa = i * ca, ob = i * cb;
    for (let c = 0; c < k; c++) {
      const d = da[oa + c] - db[ob + c];
      if (d > tolerance || d < -tolerance) { diff++; break; }
    }
  }
  return n ? diff / n : 0;
}

/// Encodes 8-bit RGBA pixels as a PNG (filter 0). For the tests, and for nothing that ships.
export function encodePng(width, height, rgba) {
  const crcTable = Array.from({ length: 256 }, (_, n) => { let c = n; for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1; return c >>> 0; });
  const crc = (b) => { let c = 0xffffffff; for (const x of b) c = crcTable[(c ^ x) & 0xff] ^ (c >>> 8); return (c ^ 0xffffffff) >>> 0; };
  const chunk = (type, body) => {
    const len = Buffer.alloc(4); len.writeUInt32BE(body.length);
    const tb = Buffer.concat([Buffer.from(type, "latin1"), body]);
    const c = Buffer.alloc(4); c.writeUInt32BE(crc(tb));
    return Buffer.concat([len, tb, c]);
  };
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0); ihdr.writeUInt32BE(height, 4); ihdr[8] = 8; ihdr[9] = 6;
  const raw = Buffer.alloc((width * 4 + 1) * height);
  for (let y = 0; y < height; y++) Buffer.from(rgba.buffer, rgba.byteOffset + y * width * 4, width * 4).copy(raw, y * (width * 4 + 1) + 1);
  return Buffer.concat([SIG, chunk("IHDR", ihdr), chunk("IDAT", zlib.deflateSync(raw)), chunk("IEND", Buffer.alloc(0))]);
}
