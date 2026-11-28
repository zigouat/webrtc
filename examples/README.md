# Examples

A collection of examples demonstrating how to use the library.

The examples are a rewrite of the [pion](https://github.com/pion/webrtc) examples in Zig.

### Media API

* [Play from Disk](play-from-disk): Demonstrates how to send video to your browser from a file saved to disk.
* [Play from Disk Renegotiation](play-from-disk-renegotiation): an extension of the play-from-disk example, but demonstrates how you can add/remove video tracks from an already negotiated PeerConnection.
* [Reflect](reflect): Demonstrates how to send video from your browser to the server and back to your browser.
* [Broadcast](broadcast): The broadcast example demonstrates how to broadcast a video to multiple peers. A broadcaster uploads the video once and the server forwards it to all other peers.

### Data Channel API
* [Data Channels](data-channels): The data-channels example shows how you can send/recv DataChannel messages from a web browser.
* [Data Channels Flow Control](data-channels-flow-control): Example data-channels-flow-control shows how to use the DataChannel API efficiently. You can measure the amount the rate at which the remote peer is receiving data, and structure your application accordingly.

### Miscellaneous
* [ICE Restart](ice-restart): Example ice-restart demonstrates how a WebRTC connection can roam between networks. This example restarts ICE in a loop and prints the new addresses it uses each time.

### Usage

All examples will start a web server at port `9000` that will serve the javascript/html files. Head to your browser and open `http://localhost:9000` to start playing the video.

For building the project, check each example's README.md for instructions. Most examples can be built and run with the following command:

```bash
zig build run-<app-name> -- <args>
```

Where `<app-name>` the name of the example (.e.g. broadcast, data_channels, ...) and `<args>` are the arguments for the example. For example, the play-from-disk example takes a single argument, which is the path to the ivf file to play.