# WebSocket in Zig

This is a simple implementation of minimal websocket in Zig 0.16.0

## Demo

Run the server with:

```sh
zig build run
```

For the client, run the minimal js client with:

```sh
node -i -e "require('./js-client/websocket-client.js')"
```

Then you can use the variable `ws` to interact with the websocket client and send data to the server.
