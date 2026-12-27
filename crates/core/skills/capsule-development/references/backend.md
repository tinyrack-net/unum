Use relative .js imports outside public/ for backend modules. Match new URL(request.url).pathname and request.method. Validate await request.json() before writing. Return Response.json(data,{status:400}) for invalid input. Serve static assets with env.ASSETS.fetch(request). Keep initial loading read-only. Source limit: 64 files, 128 KiB each, 256 KiB total.

- Native forms: GET `/` opens, POST `/` submits named fields as JSON. Return escaped text/html (h1, h2, p, ul/li, strong, form, named text/hidden input and buttons). For form-only Capsules use `code` instead of files: `export default async (fields,ctx)=>htmlString`.

- A GET without a generation always reads current data, also after a refresh or tool stored new data. A POST needs the exact current generation; reload after a conflict and never repeat an uncertain write. Backend calls share the chat limits (256 calls, 600 s).
