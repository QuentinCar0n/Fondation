// TCP proxy between the iPhone app and the throwaway daemon. The simulator shares the Mac's
// network, so a real network cut (Network Link Conditioner) would also cut the Mac app and the
// orchestrator. The iPhone talks to the daemon through this proxy; `cut(ms)` drops every open
// connection and refuses new ones for that long (scenario E3), then lets them through again.
// `limit(bytesPerSecond)` slows what the host sends, all connections together, and `sent` counts it: a slow
// remote connection, as near as the bench comes (MD4, MD5).
// `refuse(path)` answers in the daemon's place, for this path only: the host is there and says no (DR3, DR4).

import net from "node:net";

export class CutProxy {
  constructor({ listenPort, targetPort, host = "127.0.0.1" }) {
    this.listenPort = listenPort;
    this.targetPort = targetPort;
    this.host = host;
    this.sockets = new Set();
    this.cutUntil = 0;
    this.refusal = null;
    this.rate = 0; // bytes per second, 0: as fast as it goes
    this.free = 0; // when the line is free again
    this.sent = 0;
    this.server = net.createServer((client) => {
      if (Date.now() < this.cutUntil) { client.destroy(); return; }
      const upstream = net.connect(this.targetPort, this.host);
      this.sockets.add(client); this.sockets.add(upstream);
      const drop = () => { client.destroy(); upstream.destroy(); this.sockets.delete(client); this.sockets.delete(upstream); };
      client.on("error", drop); upstream.on("error", drop);
      client.on("close", drop); upstream.on("close", drop);
      // A client sends one request at a time on a connection, so a request starts a chunk.
      client.on("data", (chunk) => {
        if (this.refusal && chunk.subarray(0, 400).toString("latin1").split("\r\n")[0].match(/^POST (\S+)/)?.[1] === this.refusal.path) {
          this.refusal.count++;
          const body = JSON.stringify({ error: this.refusal.error });
          // The answer leaves whole: what is still on its way from the client is read and dropped.
          upstream.removeListener("close", drop);
          upstream.destroy();
          client.removeAllListeners("data");
          client.resume();
          client.end(`HTTP/1.1 ${this.refusal.status} Refused\r\ncontent-type: application/json\r\ncontent-length: ${Buffer.byteLength(body)}\r\nconnection: close\r\n\r\n${body}`);
          return;
        }
        if (!upstream.write(chunk)) { client.pause(); upstream.once("drain", () => client.resume()); }
      });
      client.on("end", () => upstream.end());
      upstream.on("data", (chunk) => {
        this.sent += chunk.length;
        if (!this.rate) { if (!client.write(chunk)) { upstream.pause(); client.once("drain", () => upstream.resume()); } return; }
        // One chunk of a connection waits for its turn; the next one is not read before it left.
        const now = Date.now();
        this.free = Math.max(now, this.free) + (1000 * chunk.length) / this.rate;
        upstream.pause();
        setTimeout(() => { if (!client.destroyed) client.write(chunk); upstream.resume(); }, this.free - now);
      });
      upstream.on("end", () => client.end());
    });
  }
  get base() { return `http://${this.host}:${this.listenPort}`; }
  start() { return new Promise((ok, ko) => { this.server.once("error", ko); this.server.listen(this.listenPort, this.host, ok); }); }
  cut(ms) {
    this.cutUntil = Date.now() + ms;
    for (const s of this.sockets) s.destroy();
    this.sockets.clear();
  }
  limit(bytesPerSecond) { this.rate = bytesPerSecond; this.free = 0; }
  /// Every POST to `path` is answered with `status` until `allow()`, which gives how many were refused.
  refuse(path, { status = 500, error = "The host refused this message" } = {}) { this.refusal = { path, status, error, count: 0 }; }
  allow() {
    const n = this.refusal?.count ?? 0;
    this.refusal = null;
    return n;
  }
  stop() { for (const s of this.sockets) s.destroy(); return new Promise((ok) => this.server.close(ok)); }
}
