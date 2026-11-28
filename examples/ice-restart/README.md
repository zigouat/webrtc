# ICE Restart

Demonstrates ICE restart. The browser offers a data channel, and the server sends the current time on it every 3 seconds. Clicking **ICE Restart** sends a new offer with fresh ICE credentials; the server restarts its ICE agent, gathers its candidates again and answers. The data channel keeps working across restarts.

## Instructions

```bash
zig build run-ice_restart
```

This starts a web server on port `9000`. Open `http://localhost:9000`, then click **ICE Restart** and watch the ICE connection state and selected candidate pair update.
