// TCP proxy between the iPhone app and the throwaway daemon. The simulator shares the Mac's
// network, so a real network cut (Network Link Conditioner) would also cut the Mac app and the
// orchestrator. The iPhone talks to the daemon through this proxy; `cut(ms)` drops every open
// connection and refuses new ones for that long (scenario E3), then lets them through again.

import net from "node:net";

export class CutProxy {
  constructor({ listenPort, targetPort, host = "127.0.0.1" }) {
    this.listenPort = listenPort;
    this.targetPort = targetPort;
    this.host = host;
    this.sockets = new Set();
    this.cutUntil = 0;
    this.server = net.createServer((client) => {
      if (Date.now() < this.cutUntil) { client.destroy(); return; }
      const upstream = net.connect(this.targetPort, this.host);
      this.sockets.add(client); this.sockets.add(upstream);
      const drop = () => { client.destroy(); upstream.destroy(); this.sockets.delete(client); this.sockets.delete(upstream); };
      client.on("error", drop); upstream.on("error", drop);
      client.on("close", drop); upstream.on("close", drop);
      client.pipe(upstream); upstream.pipe(client);
    });
  }
  get base() { return `http://${this.host}:${this.listenPort}`; }
  start() { return new Promise((ok, ko) => { this.server.once("error", ko); this.server.listen(this.listenPort, this.host, ok); }); }
  cut(ms) {
    this.cutUntil = Date.now() + ms;
    for (const s of this.sockets) s.destroy();
    this.sockets.clear();
  }
  stop() { for (const s of this.sockets) s.destroy(); return new Promise((ok) => this.server.close(ok)); }
}
