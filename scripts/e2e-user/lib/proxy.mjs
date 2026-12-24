// TCP proxy between the iPhone app and the throwaway daemon. The simulator shares the Mac's
// network, so a real network cut (Network Link Conditioner) would also cut the Mac app and the
// orchestrator. The iPhone talks to the daemon through this proxy; `cut(ms)` drops every open
// connection and refuses new ones for that long (scenario E3), then lets them through again.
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
      upstream.pipe(client);
    });
  }
  get base() { return `http://${this.host}:${this.listenPort}`; }
  start() { return new Promise((ok, ko) => { this.server.once("error", ko); this.server.listen(this.listenPort, this.host, ok); }); }
  cut(ms) {
    this.cutUntil = Date.now() + ms;
    for (const s of this.sockets) s.destroy();
    this.sockets.clear();
  }
  /// Every POST to `path` is answered with `status` until `allow()`, which gives how many were refused.
  refuse(path, { status = 500, error = "The host refused this message" } = {}) { this.refusal = { path, status, error, count: 0 }; }
  allow() {
    const n = this.refusal?.count ?? 0;
    this.refusal = null;
    return n;
  }
  stop() { for (const s of this.sockets) s.destroy(); return new Promise((ok) => this.server.close(ok)); }
}
