import WebSocket from 'ws';

global.ws = new WebSocket('ws://localhost:3000/ws');
ws.on('error', console.error);

ws.on('open', function open() {
  console.log("Connected to server on port 3000!");
});

ws.on('close', function open() {
  console.log("Connection closed!");
});

ws.on('message', function message(data) {
  console.log('received: %s', data);
});

ws.on('pong', function pong(){
  console.log('PONG!');
})
