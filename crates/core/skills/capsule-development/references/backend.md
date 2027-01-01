Use relative .js imports outside public/ for backend modules. Match new URL(request.url).pathname and request.method. Validate the shape, types and bounds of `await request.json()` before use. Return Response.json(data,{status:400}) for invalid input. Serve static assets with env.ASSETS.fetch(request). Keep initial loading read-only. Source limit: 2 MiB total including paths and entry overhead.

For large upstream responses use `fetch(url)` with `for await (const chunk of response.body)` when the body is present. Consume bytes incrementally; break cancels. Decode split UTF-8 using `TextDecoder.decode` on an instance with `{stream:true}`, then flush. Return a small result, not the stream. This does not change frontend bridge limits.


- Native forms: GET `/` opens, POST `/` submits named fields as JSON. Return escaped text/html (h1, h2, p, ul/li, strong, form, named text/hidden input and buttons). For form-only Capsules use `code` instead of files: `export default async (fields,ctx)=>htmlString`.

- Requests are independent. Send the full list to total, the text to transform or the query to look up on each call. Return the answer in that response. A later GET cannot recover a previous POST result. Never repeat an uncertain external write. Backend calls share the chat limits (256 calls, 600 s).

## TCP sockets

Live installed agent tool `ctx` or `server.js` POST `env` (use `env.net`, `env.vault`). No GET, preview, dry run, automatic refresh or standalone runtime. Check [network and credential grants](permissions.md) independently. Do not expose an arbitrary socket proxy to a page.

```js
const socket = await ctx.net.connect({hostname: 'mail.example.com', port: 465});
try {
  // After checking the greeting, EHLO response and advertised mechanisms:
  const {username, password} = ctx.vault.get('mail');
  const auth = ctx.net.base64`\0${username}\0${password}`;
  await socket.write`AUTH PLAIN ${auth}\r\n`;
  const reply = await socket.readLine();
  if (!reply?.startsWith('235 ')) throw Error('Authentication failed');
} finally { await socket.close(); }
```

- Use a DNS hostname and explicit port. `tls://host:port` covers TLS (default). Plaintext requires `tcp://host:port`. STARTTLS needs both grants. For STARTTLS use `tls:false`, complete the protocol negotiation, check success, then `await socket.startTls()` before any credential write. Never fall back to plaintext.
- `read(n)` returns up to n bytes, `readExactly(n)` errors on partial EOF, `readLine(n)` returns UTF-8 without CRLF. All return null on clean EOF. Default read/line size 64 KiB. Await each operation. Handles expire at run end.
- `write`, `net.bytes`, `net.base64`, `net.hex` accept a tagged template or a single input (text, Uint8Array, opaque field or composition). Encodings and fields are opaque: never interpolate into ordinary strings, serialize, log or store. Login fields: username/password. API token: token or `.field(name)` for custom fields.
- Bind `mail` to a login for `tls://mail.example.com:465` in the capsule UI. Only authorize a trusted capsule and endpoint: the server receives the bytes and can return or forward them. Never return raw authentication replies.
