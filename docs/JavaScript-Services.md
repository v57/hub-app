# JavaScript Services

Write a service in JavaScript, publish it once, and every device that shares JavaScript services with your hub runs it:
Macs, iPhones and iPads. The hub keeps the code. A call goes to a free device, like a call to any other API.

A service can work with files, pictures, video, web pages, translation and Apple Intelligence, through functions Hub
gives it (`hub.…` below). JavaScript services need macOS 14 or iOS 17 or later, and a hub-server with the shared store
(its `hub/store/…` APIs). Devices on Linux, Android and Apple TV can call them, but don’t run them.

## Turn it on

1. On each device that should run services, open **Shared Services** under this device, and turn on
   **Share with …** on the **JavaScript services** card. It’s off until you do.
2. If the device isn’t an owner’s, the hub’s owner allows `js/*` once under **Requests**. Services published later need
   nothing more.

A new service, or a new version of one, is on all of them a moment after you publish it. You don’t approve it on each
device: turning the switch on trusts everyone who may publish to that hub.

**On iPhone and iPad** services run while Hub is on screen. **Farm** keeps the screen on.

## Write one

A service is a folder with a `service.json` and JavaScript modules.

`hello/service.json`:

```json
{
  "name": "Hello",
  "functions": {
    "greet": { "description": "Greets by name", "input": { "name": "Ann" } },
    "count": { "description": "Counts to a number", "stream": true }
  }
}
```

`hello/service.js`:

```js
export async function greet({ name }) {
  return { text: `Hello, ${name}`, from: hub.device.name }
}

export async function* count(to, { signal }) {
  for (let i = 1; i <= to && !signal.aborted; i++) yield i
}
```

The folder’s name is the service’s id, so these are `js/hello/greet` and `js/hello/count`.

### service.json

| Key | What it is |
|---|---|
| `functions` | The functions the service offers, by the name `main` exports. Needed. |
| `id` | Lowercase letters, digits and dashes. The folder’s name if left out. |
| `name`, `description`, `version` | Shown in Hub. |
| `symbol` | An SF Symbol, shown in Hub on Apple devices. |
| `main` | The module that exports the functions, `service.js` if left out. |
| `hosts` | Internet hosts the service may reach besides addresses in a call’s input: `"api.example.com"`, `"*.example.com"`, `"nas.local:8080"`. |

A function’s settings, all optional:

| Key | What it is |
|---|---|
| `description`, `input`, `output` | What it does, with an example input and output, for people and agents that look the API up. |
| `stream` | `true` for an `async function*`: each `yield` goes to the caller at once. |
| `limit` | How many calls a device takes at the same time, 1 to 16. 1 if left out. |
| `timeout` | Seconds a call may take, up to a day. An hour if left out. |

A package is at most 4 MB. Pass big files to a call as addresses and fetch them with `hub.files.fetch`.

### Input, output and errors

- Input and output are JSON. A function gets the input first, then `{ signal }`.
- `signal` is an [AbortSignal](https://developer.mozilla.org/docs/Web/API/AbortSignal): it’s aborted when the caller
  cancels or leaves. The function then has two seconds to end by itself.
- An error reaches the caller with its message, file and line. Give it a `code` to let callers tell errors apart:
  `throw Object.assign(new Error('No such song'), { code: 'not_found' })`.
- `import` works between the package’s own files, with relative paths. There’s no npm: bundle what you need.
- Variables outside functions may still be there in the device’s next call, or not. Don’t rely on them.

## Publish it

With the `hub` command line:

```bash
hub js publish ./hello
```

| Command | What it does |
|---|---|
| `hub js check <folder>` | Checks a package without publishing it. |
| `hub js publish <folder>` | Publishes it, or a new version of it. |
| `hub js list` | Lists what’s published, and which devices offer each function. |
| `hub js call hello/greet '{"name":"Ann"}'` | Calls a function. A stream prints one line per value. |
| `hub js remove hello` | Removes it from the hub and its devices. |
| `hub js key` | Prints the public key this command signs in with. |

`--hub <address>` picks a hub, `--key <file>` signs in with a key of its own (made if it’s missing), and `--json` prints
JSON.

Publishing needs the permission **JavaScript: Publish services**: give it to the command’s key once under
**Permissions**. Owners have it. The hub gets its list of services when an owner first publishes, or first turns
**Share with …** on.

In Hub, a hub’s **Services** page lists the published services with their revision and who published them. On an
owner’s device, **Remove…** takes one away; others who may publish use `hub js remove`.

## What a service can use

### Files

Each call has a folder of its own, deleted when the call ends. Paths are relative to it: `pages/index.html`.

| Function | What it does |
|---|---|
| `hub.files.fetch(files)` | Downloads `{ path, url, sha256 }`, or a list of them. With a `sha256` the file is checked and kept on the device for the next calls. Returns `{ files, downloaded, bytes }`. |
| `hub.files.read(path, as)` | Reads a file as `'text'` (if left out), `'json'`, `'data'` (a `Uint8Array`) or `'blob'`. |
| `hub.files.write(path, data)` | Writes text, bytes or a `Blob`. |
| `hub.files.list()` | `[{ path, size }]`. |
| `hub.files.remove(path)` | Deletes a file. |

### Network

A service reaches only the addresses in the call’s input, and the `hosts` in its `service.json`. `fetch` itself reaches
only the package’s own files.

| Function | What it does |
|---|---|
| `hub.fetch(url, { method, headers, body })` | A request. Returns `{ ok, status, headers, data, text(), json() }`. Answers up to 32 MB. |
| `hub.upload(path, url, { method, headers })` | Sends a file, with `PUT` if left out. Fails when the server refuses it. |

### Web pages

`hub.web.open` opens a page from the call’s folder and draws it at any size, whatever the device’s screen is.

```js
const page = await hub.web.open('index.html', { width: 1920, height: 1080, scale: 2, ready: () => window.isReady })
await page.run(title => { document.querySelector('h1').textContent = title }, 'Hello')
await page.snapshot('hello.png')
await page.close()
```

| Function | What it does |
|---|---|
| `hub.web.open(path, { width, height, scale, ready, timeout })` | Opens a page, and waits until `ready`, a function in the page, returns something true. `scale` is pixels per point. |
| `page.run(f, ...args)` | Runs a function in the page and returns its result. It sees the page, not the service’s variables. |
| `page.snapshot(to, { quality })` | Saves a picture: `.png`, `.jpg`, `.heic` or `.avif`. |
| `page.record({ draw, frames, fps, codec, quality, to })` | Makes a video, see below. |
| `page.resize({ width, height, scale })` | Changes its size. |
| `page.errors()` | Errors the page’s own scripts had, and files it asked for that aren’t in the folder. |
| `page.close()` | Closes it. Pages left open close with the call. |

`page.record` draws a video one frame at a time, so it’s exact however fast the device is. `draw` runs in the page with
each value of `frames`, and should show that moment. A frame that is a list of values is drawn once for each and
averaged, which makes motion blur. The video is a `.mov` in `hevc` (10-bit) or `prores`, with an even width and height.

```js
const frames = Array.from({ length: 120 }, (_, i) => i / 60)
for await (const { frame } of page.record({ draw: t => window.show(t), frames, fps: 60, to: 'film.mov' })) yield { frame }
await hub.upload('film.mov', input.upload)
```

A page can’t reach the network either: fetch its files into the folder first. A call can have four pages open.

### Pictures, video, text

| Function | What it does |
|---|---|
| `hub.image.encode(from, to, { quality })` | Converts a picture to the format of `to`’s ending. |
| `hub.image.isSensitive(path)` | Whether a picture or video contains sensitive content. iPhone and iPad only. |
| `hub.video.encode(from, to, { quality, width, height })` | Converts a video to HEVC. |
| `hub.text.translate(text, { from, to })` | Translates between languages installed on the device: `{ from: 'en', to: 'de' }`. |
| `hub.llm.chat(messages)` | Asks Apple Intelligence’s on-device model. A text, or `[{ role, content }]`. |

### The device

- `hub.device`: `name`, `platform`, `model`, `os`, `cores`, `memory`, and `supports` (`translate`, `llm`,
  `sensitiveContent`).
- `await hub.device.status()`: `heat` (`nominal`, `fair`, `serious` or `critical`), `lowPower`, and `freeMemory` on
  iPhone and iPad.
- `hub.id`, `hub.revision`: the service’s own.
- `hub.log(...)` writes to the device’s system log. `console.log` does the same.

What a device can’t do now fails with the code `unavailable`: Apple Intelligence it doesn’t have, a page while it’s too
hot or low on memory. The hub may have another device that can, so call again.

## What keeps it safe

- Only owners, and keys with the publishing permission, can publish. Every device that shares runs what they publish.
- A service is always under `js/<id>/`. It can’t replace another API of the hub, or call one.
- It sees its call’s folder and nothing else of the device: no other files, photos, contacts or keys.
- Each call runs in a process of its own. A crash or an endless loop ends that call only.
- The input of a call decides which addresses a service reaches, so callers can point it at addresses the device can
  see on its network. Give the permission to call a service to those you’d trust with that.

See [Privacy and Security](Privacy-and-Security.md).
